#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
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

    /// A body only the web renderer draws (inline math), different for every row (and for every `salt`: a body
    /// the renderer has not measured before).
    static func mathItem(_ index: Int, salt: String = "") -> FeedItem {
        let body = "Step \(index)\(salt): the backoff follows $d_n = \\min(d_{\\max}, d_0 2^n)$ with jitter, "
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

    static func rig(rows n: Int, height: CGFloat = 874, salt: String = "") async -> Rig {
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(),
                                      control: FeedListControl())
        // In the test host's scene when there is one (as the app's Feed is).
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: height)
        let table = list.makeView()
        rigTables.add(table)
        window.rootViewController = FeedCollectionController(collection: table)
        window.makeKeyAndVisible()
        list.update(items: (0 ..< n).map { mathItem($0, salt: salt) }, header: AnyView(EmptyView()), signature: AnyHashable(0),
                    headerContent: AnyHashable(0))
        await FeedVisibleRowsTests.settle(window, list, rows: n)
        await idle(window, seconds: 0.4)
        return Rig(list: list, window: window)
    }

    /// Takes the Feed out of its window and lets it go, as a test ends.
    static func tearDown(_ rig: Rig) {
        rig.window.rootViewController = nil
        rig.window.isHidden = true
    }

    /// Lets the run loop turn (layout, the list's settle task, web view callbacks) for `seconds`.
    static func idle(_ window: UIWindow, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Waits up to `seconds` for `done`.
    static func wait(seconds: Double, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Event rows the table shows on screen (every row here has a web body).
    static func visibleWebRows(_ table: UITableView) -> Int { onScreenCells(table).count }

    /// The cells the table shows on screen, by their rows' rects (not `visibleCells`: a cell an accessibility
    /// walk prepared can sit there at a frame that is not its row's).
    static func onScreenCells(_ table: UITableView) -> [UITableViewCell] {
        (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 && table.bounds.intersects(table.rectForRow(at: $0)) }
            .compactMap { table.cellForRow(at: $0) }
    }

    static func webHost(in view: UIView) -> WebMarkdownUIView? {
        if let host = view as? WebMarkdownUIView { return host }
        for subview in view.subviews { if let host = webHost(in: subview) { return host } }
        return nil
    }

    /// The cell's body holds a web view.
    static func holdsWebView(_ cell: UITableViewCell) -> Bool { webHost(in: cell)?.isShowing == true }

    /// Every row cell in the table's view tree that holds a web view: on screen or not, hidden or not.
    static func holders(_ table: UITableView) -> String {
        var cells: [FeedRowCell] = []
        func walk(_ view: UIView) {
            if let cell = view as? FeedRowCell { cells.append(cell); return }
            view.subviews.forEach(walk)
        }
        walk(table)
        let shown = Set(onScreenCells(table).map(ObjectIdentifier.init))
        let rows = cells.filter(holdsWebView).map { cell in
            "\(cell.layout?.key.item.id ?? "?")[\(shown.contains(ObjectIdentifier(cell)) ? "on" : "off") y=\(Int(cell.frame.minY))]"
        }
        return "cells=\(cells.count) holding=\(rows.count) \(rows.joined(separator: " "))"
    }

    /// Every Feed table this suite made (weak): a leftover from any earlier test is counted until it goes.
    static let rigTables = NSHashTable<UITableView>.weakObjects()

    /// Hosts holding a web view in a Feed row of a table this suite made (other suites run beside this one, in
    /// the same process: their Feeds and transcripts are not counted).
    static var feedHosts: Int {
        let tables = rigTables.allObjects
        return renderer.hostViews.filter { host in
            sequence(first: host as UIView, next: { $0.superview }).contains { view in tables.contains { $0 === view } }
        }.count
    }

    /// Where each host holding a web view lives (its row, whether its cell is in a window and the table, its
    /// engine), for a failure's message.
    static func hostPlaces(_ table: UITableView) -> String {
        renderer.hostViews.map { host -> String in
            let cell = sequence(first: host as UIView, next: { $0.superview }).compactMap { $0 as? FeedRowCell }.first
            let id = cell?.layout?.key.item.id ?? "-"
            let inTable = cell.map { $0.isDescendant(of: table) } ?? false
            let shown = cell.flatMap { c in table.indexPath(for: c).map { table.cellForRow(at: $0) === c } } ?? false
            let owner = sequence(first: host as UIView, next: { $0.superview }).compactMap { $0 as? UITableView }.first
            let window = host.window === table.window ? "rig" : host.window.map { "other(\($0.isHidden ? "hidden" : "shown") root=\($0.rootViewController != nil))" } ?? "none"
            let chain = sequence(first: cell?.superview, next: { $0?.superview }).prefix(4).map { $0.map { String(describing: type(of: $0)) } ?? "nil" }.joined(separator: "<")
            return "\(id)[win=\(window) table=\(inTable) ownTable=\(owner.map { $0 === table ? "rig" : "other(window=\($0.window != nil))" } ?? "none") shown=\(shown) engine=\(host.engine) chain=\(chain)]"
        }.joined(separator: " ")
    }

    /// One line a test reports (stdout, and an attachment the result bundle keeps).
    static func report(_ name: String, _ line: String) {
        let text = "WEBBOUND \(name) \(line)"
        print(text)
        Attachment.record(text, named: "webbound-\(name).txt")
    }

    /// Runs `body` on a Feed of `n` math rows, then lets the Feed go (its window, list, table and cells) and
    /// expects nothing held: no row of any Feed this suite made holds a web view, and no web view is alive that
    /// nothing holds (not idle, not measuring). Absolute, not relative to the test's start: a web view an earlier
    /// rig left behind is the leak this suite is about.
    static func withRig(rows n: Int, _ name: String, salt: String = "", sourceLocation: SourceLocation = #_sourceLocation,
                        _ body: @MainActor (Rig) async -> Void) async {
        do {
            let rig = await rig(rows: n, salt: salt)
            await body(rig)
            tearDown(rig)
        }
        await expectNothingHeld(name, sourceLocation: sourceLocation)
    }

    static func expectNothingHeld(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        await wait(seconds: 8) { feedHosts == 0 && renderer.census.held - renderer.census.hosts <= 0 }
        let census = renderer.census
        report("\(name)-teardown", "feedHosts=\(feedHosts) {\(census)}")
        #expect(feedHosts == 0, "\(feedHosts) Feed rows still hold a web view after their Feed went: \(census)",
                sourceLocation: sourceLocation)
        #expect(census.held - census.hosts <= 0, "\(census.held - census.hosts) web views alive that nothing holds: \(census)",
                sourceLocation: sourceLocation)
    }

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
        await Self.withRig(rows: n, "ax-walk") { rig in
            // The rows on screen have painted and taken their own heights: no row comes on screen during the walk
            // because a row above it changed height (that row would rightly take a web view).
            await Self.wait(seconds: 8) { Self.onScreenCells(rig.table).allSatisfy { Self.webHost(in: $0)?.isPainted == true } }
            await Self.idle(rig.window, seconds: 0.3)
            Self.renderer.resetPeak()
            let before = Self.renderer.census
            var kept: [UITableViewCell] = []
            // A cell the walk is handed holds no web view, then or later: each one made starts a WebContent
            // process, whatever takes it back afterwards.
            var heldWhenMade = 0
            let onScreenBefore = Set(Self.onScreenCells(rig.table).map(ObjectIdentifier.init))
            for row in 0 ..< n {
                guard let cell = Self.accessibilityCell(rig.table, IndexPath(row: row, section: 1)) else { continue }
                kept.append(cell)
                if !onScreenBefore.contains(ObjectIdentifier(cell)), Self.holdsWebView(cell) { heldWhenMade += 1 }
            }
            await Self.idle(rig.window, seconds: 0.5)
            let after = Self.renderer.census
            let onScreen = Set(Self.onScreenCells(rig.table).map(ObjectIdentifier.init))
            let offScreenHolders = kept.filter { !onScreen.contains(ObjectIdentifier($0)) && Self.holdsWebView($0) }.count
            let visible = Self.visibleWebRows(rig.table)
            let rows = Self.holders(rig.table)
            Self.report("ax-walk", "rows=\(n) visible=\(visible) kept=\(kept.count) heldWhenMade=\(heldWhenMade) made=\(after.created - before.created) offScreenHolders=\(offScreenHolders) feedHosts=\(Self.feedHosts) before{\(before)} after{\(after)} \(rows) hosts: \(Self.hostPlaces(rig.table))")
            #expect(kept.count == n, "the walk got \(kept.count) cells for \(n) rows")
            #expect(heldWhenMade == 0, "\(heldWhenMade) cells the walk was handed for rows off screen held a web view")
            #expect(after.created == before.created, "the walk made \(after.created - before.created) web views (one WebContent process each)")
            #expect(offScreenHolders == 0, "\(offScreenHolders) cells the walk built for rows off screen hold a web view")
            #expect(after.peak <= Self.bound, "\(after.peak) web views alive at once (bound \(Self.bound)): \(after)")
            #expect(Self.feedHosts <= visible, "\(Self.feedHosts) Feed rows hold a web view with \(visible) web rows on screen: \(after) \(rows)")
            kept.removeAll()
        }
    }

    // MARK: Long scroll

    /// Scrolling through many web rows, pausing so they settle: the rows on screen hold web views, nothing else
    /// does, and the app never holds more than the bound.
    @Test func aLongScrollHoldsOnlyTheRowsOnScreen() async {
        let n = 150
        await Self.withRig(rows: n, "long-scroll") { rig in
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
                if census.live > Self.bound || Self.feedHosts > visible, worst.isEmpty {
                    worst = "step \(step) y=\(Int(table.contentOffset.y)): \(census) feedHosts=\(Self.feedHosts) visible=\(visible) \(Self.holders(table))"
                }
            }
            await Self.idle(rig.window, seconds: 0.4)
            let end = Self.renderer.census
            let visible = Self.visibleWebRows(table)
            Self.report("long-scroll", "rows=\(n) steps=\(step) visible=\(visible) feedHosts=\(Self.feedHosts) end{\(end)} first-over{\(worst)}")
            #expect(step > 20, "the scroll took \(step) steps")
            #expect(worst.isEmpty, "over the bound or held off screen: \(worst)")
            #expect(end.peak <= Self.bound, "\(end.peak) web views alive at once (bound \(Self.bound)): \(end)")
            #expect(Self.feedHosts <= visible, "\(Self.feedHosts) Feed rows hold a web view with \(visible) web rows on screen: \(end)")
        }
    }

    // MARK: Why they outlived their cells

    /// A row that leaves the screen gives its web view back then, not when the table next reuses its cell: a
    /// cell parked in the reuse queue (or kept by an accessibility walk) is never dequeued again on time.
    @Test func aRowThatLeavesTheScreenGivesItsWebViewBack() async {
        await Self.withRig(rows: 30, "leave") { rig in
            let table = rig.table
            // The settled Feed: its rows on screen render their web bodies.
            let shown = table.visibleCells.filter(Self.holdsWebView)
            #expect(!shown.isEmpty, "no row on screen holds a web view after the Feed settled")
            // The Feed gets shorter (no new row comes in to reuse a cell): the rows below its new bottom leave.
            rig.window.frame.size.height = 260
            await Self.idle(rig.window, seconds: 0.4)
            let onScreen = Set(Self.onScreenCells(table).map(ObjectIdentifier.init))
            let departed = shown.filter { !onScreen.contains(ObjectIdentifier($0)) }
            let stillHolding = departed.filter(Self.holdsWebView).count
            let census = Self.renderer.census
            let visible = Self.visibleWebRows(table)
            Self.report("leave", "shown=\(shown.count) departed=\(departed.count) stillHolding=\(stillHolding) visible=\(visible) feedHosts=\(Self.feedHosts) {\(census)} \(Self.holders(table))")
            #expect(!departed.isEmpty, "no row left the screen")
            #expect(stillHolding == 0, "\(stillHolding) of \(departed.count) cells that left the screen still hold a web view")
            #expect(Self.feedHosts <= visible, "\(Self.feedHosts) Feed rows hold a web view with \(visible) web rows on screen: \(census)")
        }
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
        var census = Self.renderer.census
        await Self.wait(seconds: 8) {
            census = Self.renderer.census
            return census.held <= before
        }
        Self.report("teardown", "heldBefore=\(before) heldWithFeed=\(held) {\(census)}")
        #expect(census.held <= before, "\(census.held - before) web views still alive with no Feed: \(census)")
    }

    // MARK: The swap

    /// A row on screen shows its body's text until its web view has drawn, at the row's height: when the web
    /// view paints (the fallback hides in the same frame), the row keeps its height and the row being read does
    /// not move. Its accessibility label is the body's plain text throughout.
    @Test func aRowKeepsItsHeightAndPlaceWhenItsWebViewPaints() async {
        await Self.withRig(rows: 30, "paint") { rig in
            let table = rig.table
            // First visit: the rows on screen render and report their heights.
            await Self.wait(seconds: 10) {
                rig.window.layoutIfNeeded()
                return Self.onScreenCells(table).allSatisfy { Self.webHost(in: $0)?.isPainted == true }
            }
            await Self.idle(rig.window, seconds: 0.5)
            // Away (the rows give their web views back) and back, so each row attaches again at its known height.
            let top = table.contentOffset
            table.setContentOffset(CGPoint(x: 0, y: top.y + 3000), animated: false)
            await Self.idle(rig.window, seconds: 0.4)
            table.setContentOffset(top, animated: false)
            rig.window.layoutIfNeeded()
            // Before the paint: fallbacks showing (nothing blank), each row's height and the read row's place.
            @MainActor func rows() -> [(id: String, height: CGFloat, y: CGFloat, fallback: Bool, painted: Bool, label: String?)] {
                Self.onScreenCells(table).compactMap { cell in
                    guard let row = cell as? FeedRowCell, let id = row.layout?.key.item.id, let host = Self.webHost(in: cell),
                          let path = table.indexPath(for: cell) else { return nil }
                    return (id, table.rectForRow(at: path).height, cell.convert(cell.bounds, to: rig.window).minY,
                            host.isShowingFallback, host.isPainted, host.accessibilityLabel)
                }.sorted { $0.y < $1.y }
            }
            var before = rows()
            // The list settles (150 ms) and grants the rows on screen their web views; sample the moment it does.
            await Self.wait(seconds: 2) {
                rig.window.layoutIfNeeded()
                let now = rows()
                if now.contains(where: { !$0.painted }) { before = now; return true }
                return false
            }
            let blank = before.filter { !$0.fallback && !$0.painted }.map(\.id)
            await Self.wait(seconds: 10) {
                rig.window.layoutIfNeeded()
                return rows().allSatisfy(\.painted)
            }
            await Self.idle(rig.window, seconds: 0.3)
            let after = rows()
            let moved = zip(before, after).filter { abs($0.height - $1.height) > 0.5 || abs($0.y - $1.y) > 0.5 }
                .map { "\($0.id) h \($0.height)->\($1.height) y \($0.y)->\($1.y)" }
            let labels = after.filter { $0.label?.contains("$") != false || $0.label?.contains("Step") != true }.map(\.id)
            Self.report("paint", "rows=\(after.count) unpaintedBefore=\(before.filter { !$0.painted }.count) blank=\(blank) moved=\(moved) labels=\(after.first?.label ?? "-")")
            #expect(before.contains { !$0.painted }, "no row was caught before its web view painted")
            #expect(blank.isEmpty, "rows with neither their text nor their web view drawn: \(blank)")
            #expect(after.map(\.id) == before.map(\.id), "other rows on screen after the paint: \(before.map(\.id)) -> \(after.map(\.id))")
            #expect(moved.isEmpty, "rows that moved or resized when their web view painted: \(moved)")
            #expect(labels.isEmpty, "rows whose accessibility label is not the body's plain text: \(labels)")
        }
    }

    /// The swap, every frame (16 ms), light and dark: from the moment the Feed lets a row attach until its web view
    /// has drawn, the row's body shows either its text (the fallback) or its drawn web view, never neither, and
    /// the row keeps its height. (The pixels are in the fleet run's video: a test bundle with no host app has no
    /// render server to read a web view's frames back from.)
    @Test(arguments: ["light", "dark"]) func theSwapFromTextToWebViewLeavesNoBlankFrame(_ appearance: String) async {
        await Self.withRig(rows: 12, "swap-\(appearance)") { rig in
            rig.window.overrideUserInterfaceStyle = appearance == "dark" ? .dark : .light
            let table = rig.table
            await Self.wait(seconds: 10) {
                rig.window.layoutIfNeeded()
                return Self.onScreenCells(table).allSatisfy { Self.webHost(in: $0)?.isPainted == true }
            }
            // Away and back: the rows on screen show their text, then attach when the Feed settles.
            let top = table.contentOffset
            table.setContentOffset(CGPoint(x: 0, y: top.y + 1500), animated: false)
            await Self.idle(rig.window, seconds: 0.4)
            table.setContentOffset(top, animated: false)
            rig.window.layoutIfNeeded()
            let hosts = Self.onScreenCells(table).compactMap { cell in Self.webHost(in: cell).map { (cell, $0) } }
            guard !hosts.isEmpty else {
                Issue.record("no web row on screen")
                return
            }
            var lines: [String] = []
            var blank: [String] = []
            var resized: [String] = []
            let heights = hosts.map { $0.0.bounds.height }
            var paintedAt: Int?
            for frame in 0 ..< 90 {
                rig.window.layoutIfNeeded()
                let states = hosts.map { _, host in host.isPainted ? "web" : host.isShowingFallback ? "text" : "none" }
                for (index, state) in states.enumerated() where state == "none" { blank.append("frame \(frame) row \(index)") }
                for (index, (cell, _)) in hosts.enumerated() where abs(cell.bounds.height - heights[index]) > 0.5 {
                    resized.append("frame \(frame) row \(index) \(heights[index])->\(cell.bounds.height)")
                }
                lines.append(String(format: "frame=%02d t=%.0fms %@", frame, Double(frame) * 16.7, states.joined(separator: " ")))
                if paintedAt == nil, states.allSatisfy({ $0 == "web" }) { paintedAt = frame }
                if let paintedAt, frame >= paintedAt + 4 { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            Attachment.record(lines.joined(separator: "\n"), named: "swap-\(appearance).txt")
            Self.report("swap-\(appearance)", "rows=\(hosts.count) frames=\(lines.count) allPaintedAt=\(paintedAt.map(String.init) ?? "never") blank=\(blank) resized=\(resized)")
            #expect(paintedAt != nil, "the rows' web views never all drew:\n\(lines.joined(separator: "\n"))")
            #expect(lines.first?.contains("text") == true, "no row showed its text before its web view drew (nothing was swapped)")
            #expect(blank.isEmpty, "frames with neither text nor a drawn web view: \(blank)")
            #expect(resized.isEmpty, "rows that changed height during the swap: \(resized)")
        }
    }

    // MARK: The transcript

    /// The chat transcript draws math through the same renderer (`MarkdownView` → `WebMarkdownView`): scrolled
    /// through sixty math messages in a lazy list, only the blocks on screen hold web views, the app never holds
    /// more than the bound, and none is held once the transcript goes.
    @Test func aTranscriptsMathHoldsWebViewsOnlyOnScreen() async {
        let n = 60
        let root = ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(0 ..< n, id: \.self) { index in
                    MarkdownView(markdown: Self.mathItem(index).markdown, margin: 16)
                }
            }
        }
        let host = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        await Self.idle(window, seconds: 1)
        guard let scroller = Self.scrollView(in: host.view) else {
            Issue.record("no scroll view in the transcript")
            return
        }
        Self.renderer.resetPeak()
        var worst = ""
        var step = 0
        while scroller.contentOffset.y + scroller.bounds.height < scroller.contentSize.height - 1, step < 200 {
            step += 1
            scroller.setContentOffset(CGPoint(x: 0, y: scroller.contentOffset.y + 300), animated: false)
            await Self.idle(window, seconds: step % 4 == 0 ? 0.3 : 0.03)
            let hosts = Self.renderer.hostViews
            let offScreen = hosts.filter { !$0.isOnScreen }.count
            let census = Self.renderer.census
            if census.live > Self.bound || offScreen > 0, worst.isEmpty {
                worst = "step \(step) y=\(Int(scroller.contentOffset.y)): \(census) offScreenHosts=\(offScreen)"
            }
        }
        let end = Self.renderer.census
        Self.report("transcript", "blocks=\(n) steps=\(step) hosts=\(Self.renderer.hostViews.count) end{\(end)} first-over{\(worst)}")
        #expect(step > 5, "the transcript scrolled \(step) steps")
        #expect(worst.isEmpty, "over the bound or held off screen: \(worst)")
        #expect(end.peak <= Self.bound, "\(end.peak) web views alive at once (bound \(Self.bound)): \(end)")
        window.rootViewController = nil
        window.isHidden = true
        await Self.wait(seconds: 8) { Self.renderer.census.hosts == 0 }
        #expect(Self.renderer.census.hosts == 0, "web views held with no transcript: \(Self.renderer.census)")
    }

    static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for subview in view.subviews { if let scroll = scrollView(in: subview) { return scroll } }
        return nil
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
        Self.report("measure", "queued=\(bodies.count) measured=\(measured) before{\(before)} after{\(after)}")
        #expect(measured == bodies.count, "measured \(measured) of \(bodies.count) bodies")
        #expect(after.measuring <= 1)
        #expect(after.peak - before.live <= 1, "measuring made \(after.peak - before.live) web views: \(after)")
    }
}
#endif

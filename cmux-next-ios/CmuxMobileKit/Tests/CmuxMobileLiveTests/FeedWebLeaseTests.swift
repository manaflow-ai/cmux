#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
import Foundation
import SwiftUI
import Testing
import UIKit

/// The renderer lends its web views by need (on screen, near it, a list out of the window), up to the cap: a view
/// that comes free goes at once to the host on screen that waits longest for one; a list that leaves the window
/// keeps its drawings until a host that needs one more takes them; a body moved by anything (not only a scroll)
/// is placed again. In the bound suite (serialized with it: its teardown check counts every Feed the suite made).
extension FeedWebEngineBoundTests {
    /// `n` hosts in a window, each with its own math body, stacked `rowHeight` apart (all on screen at 40 pt).
    static func standaloneHosts(_ n: Int, rowHeight: CGFloat = 40, tag: String) -> (UIWindow, [WebMarkdownUIView]) {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let hosts = (0 ..< n).map { index -> WebMarkdownUIView in
            let host = WebMarkdownUIView(frame: CGRect(x: 0, y: CGFloat(index) * rowHeight, width: 402, height: rowHeight))
            window.rootViewController?.view.addSubview(host)
            host.show("Host \(index) (\(tag)): $x_{\(index)} = \\frac{\(index)}{2}$", contentHeight: rowHeight)
            return host
        }
        return (window, hosts)
    }

    static func tearDown(_ window: UIWindow, _ hosts: [WebMarkdownUIView]) {
        for host in hosts {
            setNeed(host, .none)
            host.removeFromSuperview()
        }
        window.rootViewController = nil
        window.isHidden = true
    }

    // MARK: H1: a freed web view goes to a host waiting on screen

    /// More bodies on screen than the cap: the renderer lends 16, and the rest wait on their text. When one of the 16
    /// is let go, its web view goes at once (in that call, with no layout pass between) to a waiting body on screen,
    /// before one that is only near the screen though it asked last, and that body draws.
    @Test func aWebViewThatComesFreeGoesToABodyOnScreenWaitingForOne() async {
        let (window, hosts) = Self.standaloneHosts(20, tag: String(UUID().uuidString.prefix(8)))
        defer { Self.tearDown(window, hosts) }
        for host in hosts.prefix(19) { Self.setNeed(host, .visible) }
        // The last asks last, but only near the screen: a body on screen comes first.
        Self.setNeed(hosts[19], .near)
        let census = Self.renderer.census
        let holding = hosts.filter(\.isShowing)
        let waiting = hosts.filter { !$0.isShowing }
        Self.report("lease-cap", "holding=\(holding.count) waiting=\(waiting.count) census{\(census)}")
        #expect(census.live <= Self.bound, "\(census.live) web views alive (cap \(Self.bound))")
        #expect(holding.count == Self.bound, "\(holding.count) of 20 bodies hold a web view at the cap of \(Self.bound)")
        #expect(Self.waitingCount == 4, "\(Self.waitingCount) bodies wait for a web view, not 4: \(census)")
        let onScreenWaiting = waiting.filter { $0 !== hosts[19] }
        // One on screen is let go (it scrolled away): its web view goes to a body on screen at once.
        let freed = holding[0]
        Self.setNeed(freed, .none)
        let gotIt = onScreenWaiting.filter(\.isShowing)
        Self.report("lease-handoff", "gotIt=\(gotIt.count) nearGotIt=\(hosts[19].isShowing) stillWaiting=\(Self.waitingCount) census{\(Self.renderer.census)}")
        #expect(gotIt.count == 1, "\(gotIt.count) waiting bodies on screen took the freed web view in the same call")
        #expect(!hosts[19].isShowing, "the freed web view went to a body near the screen while bodies on screen waited")
        #expect(Self.renderer.census.live <= Self.bound)
        // And it draws, with nothing else asked of the list.
        if let body = gotIt.first {
            await Self.wait(seconds: 5, in: window) { body.isPainted }
            #expect(body.isPainted, "the body that took the freed web view never drew")
        }
    }

    /// At the cap, a body holding a web view goes with its screen: it is deallocated, never let go first, and its web
    /// view goes with it. A body on screen waiting for one gets a new one at once (the web view's `deinit` serves the
    /// waiters), with nothing else asked of the list: no layout pass, no scroll, no other body asking.
    @Test func aWebViewDeallocatedAtTheCapServesABodyWaitingForOne() async {
        // No copy of the array outlives `hosts`: the body removed from it below must be able to go.
        let window: UIWindow
        var hosts: [WebMarkdownUIView]
        (window, hosts) = Self.standaloneHosts(Self.bound + 1, tag: String(UUID().uuidString.prefix(8)))
        defer { Self.tearDown(window, hosts) }
        for host in hosts { Self.setNeed(host, .visible) }
        let waiting = hosts.filter { !$0.isShowing }
        #expect(!waiting.isEmpty, "no body waits with \(Self.bound + 1) on screen at the cap of \(Self.bound)")
        guard !waiting.isEmpty, let index = hosts.firstIndex(where: \.isShowing) else { return }
        // Not let go first: the body and its web view simply go (a cell the table discards, a screen deallocated).
        weak var gone = hosts[index]
        hosts[index].removeFromSuperview()
        hosts.remove(at: index)
        let served = { waiting.filter(\.isShowing).count }
        await Self.wait(seconds: 5) { gone == nil && served() == 1 }
        Self.report("lease-dealloc", "gone=\(gone == nil) waited=\(waiting.count) served=\(served()) census{\(Self.renderer.census)}")
        #expect(gone == nil, "the body that went was not deallocated")
        #expect(served() == 1, "\(served()) of \(waiting.count) waiting bodies on screen took a web view after one was deallocated under the cap")
        #expect(Self.renderer.census.live <= Self.bound)
    }

    /// At the cap, a list out of its window (`kept`) gives its web views to bodies that need one more, the one used
    /// least recently first. The lowest demand goes first, then the least recently used: a body near the screen keeps
    /// its web view though it was used longer ago than the kept ones, and a body on screen never loses one.
    @Test func aKeptWebViewGoesFirstToABodyThatNeedsItMoreLeastRecentlyUsedFirst() async {
        let (window, hosts) = Self.standaloneHosts(20, tag: String(UUID().uuidString.prefix(8)))
        defer { Self.tearDown(window, hosts) }
        // Eight near the screen, used first; eight on screen, used after them.
        let near = Array(hosts.prefix(8)), later = Array(hosts[8 ..< Self.bound])
        for host in near { Self.setNeed(host, .near) }
        for host in later { Self.setNeed(host, .visible) }
        await Self.wait(seconds: 5, in: window) { (near + later).allSatisfy(\.isPainted) }
        // The eight on screen leave with their list (another tab): kept.
        let kept = later
        for host in kept { Self.setNeed(host, .kept) }
        let keptGaveUp = kept.filter { !$0.isShowing }.count
        #expect(keptGaveUp == 0, "\(keptGaveUp) bodies whose list left the window gave their web views up with nobody waiting")
        // Four new bodies on screen need one each.
        let fresh = Array(hosts.suffix(4))
        for host in fresh { Self.setNeed(host, .visible) }
        let lost = kept.enumerated().filter { !$0.element.isShowing }.map(\.offset)
        let nearLost = near.enumerated().filter { !$0.element.isShowing }.map(\.offset)
        Self.report("lease-kept", "freshHolding=\(fresh.filter(\.isShowing).count) keptLost=\(lost) nearLost=\(nearLost) census{\(Self.renderer.census)}")
        let freshWaiting = fresh.filter { !$0.isShowing }.count
        #expect(freshWaiting == 0, "\(freshWaiting) bodies on screen wait while kept bodies hold web views")
        #expect(lost == [0, 1, 2, 3], "kept bodies that gave theirs up (oldest use first expected): \(lost)")
        #expect(nearLost.isEmpty, "bodies near the screen gave theirs up while kept bodies held web views: \(nearLost)")
        #expect(Self.renderer.census.live <= Self.bound)
    }

    // MARK: M2: a Feed that leaves its window keeps its drawings

    /// A screen pushed over the Feed, or another tab, takes its view out of the window. Coming back, every row shows
    /// its drawing from the first frame, in the same web view: no text stand-in and no new web view.
    @Test func aFeedThatLeavesItsWindowShowsItsDrawingsAtOnceWhenItComesBack() async {
        await Self.withRig(rows: 30, "return") { rig in
            let rest = await Self.restingWithRowsShown(rig)
            #expect(rest.rested, "before the Feed left its window, the Feed was not at rest within 8 s: \(rest.why)")
            let table = rig.table
            let shown = Self.onScreenCells(table).compactMap { cell in Self.webHost(in: cell).map { (cell, $0) } }
            let views = shown.map { Self.heldView($0.1) }
            let before = Self.renderer.census
            // This Feed's hosts while it left, kept to the end: the web views made for them are counted, not the
            // census's, which other suites' Feeds and warm-ups add to in the same process (T43).
            let hostsBefore = Self.webHosts(in: table)
            let feed = rig.window.rootViewController
            rig.window.rootViewController = UIViewController()
            await Self.frames(rig.window, 10)
            let keptAway = shown.filter { $0.1.isShowing }.count
            rig.window.rootViewController = feed
            var lines: [String] = []
            var standIn: [String] = []
            for frame in 0 ..< 20 {
                rig.window.layoutIfNeeded()
                let states = shown.map { $0.1.isPainted ? "web" : $0.1.isShowingFallback ? "text" : "none" }
                for (index, state) in states.enumerated() where state != "web" { standIn.append("frame \(frame) row \(index) \(state)") }
                lines.append("frame=\(frame) \(states.joined(separator: " "))")
                await Self.frames(rig.window, 1)
            }
            let same = zip(shown, views).filter { pair in pair.1 != nil && Self.heldView(pair.0.1) === pair.1 }.count
            let after = Self.renderer.census
            let made = Self.made(for: hostsBefore + Self.webHosts(in: table), since: before.created)
            Attachment.record(lines.joined(separator: "\n"), named: "webbound-return-frames.txt")
            Self.report("return", "rest=\(rest.line) rows=\(shown.count) keptAway=\(keptAway) sameView=\(same) made=\(made) madeInProcess=\(after.created - before.created) standIn=\(standIn.prefix(6))")
            let heldBefore = views.filter { $0 != nil }.count
            #expect(!shown.isEmpty && heldBefore == shown.count, "\(shown.count - heldBefore) of \(shown.count) rows on screen held no web view before leaving")
            #expect(keptAway == shown.count, "\(shown.count - keptAway) rows gave their web views up when the Feed left the window")
            #expect(standIn.isEmpty, "frames after coming back with a row not showing its drawing: \(standIn.prefix(8))")
            #expect(same == shown.count, "\(shown.count - same) rows came back in another web view")
            #expect(made == 0, "coming back made \(made) web views for the Feed's rows")
        }
    }

    /// Memory is short: the web views lists out of the window keep, and the ready ones, go (their processes exit);
    /// bodies on screen keep theirs.
    @Test func aMemoryWarningLetsGoOfTheWebViewsNoBodyShows() async {
        let (window, hosts) = Self.standaloneHosts(8, tag: String(UUID().uuidString.prefix(8)))
        defer { Self.tearDown(window, hosts) }
        for host in hosts { Self.setNeed(host, .visible) }
        let away = Array(hosts.prefix(4)), shown = Array(hosts.suffix(4))
        for host in away { Self.setNeed(host, .kept) }
        let before = Self.renderer.census
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let after = Self.renderer.census
        let awayHolding = away.filter(\.isShowing).count, shownHolding = shown.filter(\.isShowing).count
        Self.report("memory-warning", "awayHolding=\(awayHolding) shownHolding=\(shownHolding) before{\(before)} after{\(after)}")
        #expect(awayHolding == 0, "\(awayHolding) bodies out of the window kept their web views through a memory warning")
        #expect(shownHolding == 4, "\(4 - shownHolding) bodies on screen lost their web views to a memory warning")
        #expect(after.idle == 0, "\(after.idle) ready web views kept through a memory warning")
    }

    // MARK: M3: a transcript block moved without a scroll

    /// The transcript's math blocks are placed again whatever moves them, not only a scroll: with the keyboard up, a
    /// Show less above them brings blocks from far below onto the screen; then the keyboard goes down and the
    /// transcript grows over more. Each time the blocks on screen draw, the first below the screen has drawn ahead
    /// of it (within a screen, under the cap), and none more than a screen away holds a web view.
    @Test func aTranscriptBlockMovedWithoutAScrollDraws() async {
        let model = MovedTranscriptModel()
        let tag = String(UUID().uuidString.prefix(8))
        let content = UIHostingController(rootView: MovedTranscript(model: model, tag: tag))
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = root
        root.addChild(content)
        // The keyboard is up: the transcript ends 336 pt above the window's bottom.
        content.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874 - 336)
        root.view.addSubview(content.view)
        content.didMove(toParent: root)
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }
        await Self.frames(window, 10)
        guard let scroller = Self.scrollView(in: content.view) else {
            Issue.record("no scroll view in the transcript")
            return
        }
        func state(_ name: String) -> (onScreen: Int, painted: Int, far: Int) {
            let blocks = Self.blocks(in: scroller, window)
            return (blocks.onScreen.count, blocks.onScreen.filter(\.isPainted).count, blocks.far.filter(\.isShowing).count)
        }
        let start = state("start")
        // Show less above the blocks: they move up 2,600 pt, no scroll.
        let offset = scroller.contentOffset
        model.spacer = 400
        await Self.wait(seconds: 5, in: window) { let s = state("less"); return s.onScreen > 0 && s.painted == s.onScreen }
        let less = state("less")
        // The keyboard goes down: the transcript grows 336 pt, over blocks that were under it.
        content.view.frame.size.height = 874
        await Self.wait(seconds: 5, in: window) { let s = state("keyboard"); return s.onScreen > less.onScreen && s.painted == s.onScreen }
        let keyboard = state("keyboard")
        // The first block below the screen: drawn ahead of it.
        let visible = scroller.convert(scroller.bounds, to: window).intersection(window.bounds)
        let below = Self.webHosts(in: scroller).filter { $0.bounds.height > 0 && $0.convert($0.bounds, to: window).minY >= visible.maxY }
            .min { $0.convert($0.bounds, to: window).minY < $1.convert($1.bounds, to: window).minY }
        if let below { await Self.wait(seconds: 3, in: window) { below.isPainted } }
        let aheadDrawn = below?.isPainted ?? false
        let unpainted = Self.blocks(in: scroller, window).onScreen.filter { !$0.isPainted }
        Self.report("transcript-moved", "start{on=\(start.onScreen) painted=\(start.painted) far=\(start.far)} less{on=\(less.onScreen) painted=\(less.painted) far=\(less.far)} keyboard{on=\(keyboard.onScreen) painted=\(keyboard.painted) far=\(keyboard.far)} scrolled=\(scroller.contentOffset != offset) aheadDrawn=\(aheadDrawn) {\(Self.renderer.census)} unpainted: \(Self.describe(unpainted, window))")
        #expect(scroller.contentOffset == offset, "the transcript scrolled")
        #expect(start.onScreen == 0, "blocks were on screen before they moved")
        #expect(less.onScreen > 0 && less.painted == less.onScreen, "after a Show less above them, \(less.painted) of \(less.onScreen) blocks on screen drew")
        #expect(keyboard.onScreen > less.onScreen, "the keyboard's move brought no more blocks on screen")
        #expect(keyboard.painted == keyboard.onScreen, "after the keyboard moved the transcript, \(keyboard.painted) of \(keyboard.onScreen) blocks on screen drew")
        #expect(start.far + less.far + keyboard.far == 0, "blocks more than a screen away held web views")
        #expect(below != nil, "no block below the screen")
        #expect(aheadDrawn, "the block below the screen had not drawn ahead: \(below.map { Self.describe([$0], window) } ?? "-")")
    }

    // MARK: A height belongs to its render

    /// A web view's page posts its height after each render, and once before any (its own first layout, empty: 0).
    /// A host takes only the height of its view's current render: not that empty first layout (which left a Feed row
    /// with no body when the view went to another host before its own height came), and not an earlier body's.
    @Test func aHostTakesOnlyItsOwnRendersHeight() async {
        let (window, hosts) = Self.standaloneHosts(1, rowHeight: 120, tag: String(UUID().uuidString.prefix(8)))
        defer { Self.tearDown(window, hosts) }
        let host = hosts[0]
        var heights: [CGFloat] = []
        host.onHeight = { heights.append($0) }
        Self.setNeed(host, .visible)
        await Self.wait(seconds: 10, in: window) { host.isPainted && !heights.isEmpty }
        guard let view = Self.heldView(host) as? PooledWebView else {
            Issue.record("the host holds no web view")
            return
        }
        let drawn = heights
        // What the page posts before its first render (its empty layout), and for a render before this one.
        view.handle(["type": "height", "height": 0.0])
        view.handle(["type": "height", "height": 0.0, "token": NSNumber(value: -1)])
        Self.report("height-token", "drawn=\(drawn) after=\(heights)")
        #expect(!drawn.isEmpty && drawn.allSatisfy { $0 > 0 }, "the body's own height did not come: \(drawn)")
        #expect(heights == drawn, "the host took a height that is not its render's: \(heights)")
    }

    /// The same through SwiftUI, with no ready web view: each body on screen takes a new one, whose page posts its
    /// own empty layout before the body's render. Every body draws, at a height that is its own (none falls to 0 pt,
    /// gives its view back for want of a size, and stays empty).
    @Test func aBodyGivenANewWebViewDrawsAtItsOwnHeight() async {
        // Every ready web view let go: the bodies' views are made now, their pages still loading.
        Self.dropReadyWebViews()
        let tag = UUID().uuidString.prefix(8)
        let content = UIHostingController(rootView: ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(0 ..< 4, id: \.self) { index in
                    MarkdownView(markdown: "Fresh \(index) (\(tag)): $z_{\(index)} = \\sqrt{\(index + 2)}$ and a few words after it.", margin: 16)
                }
            }
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = content
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }
        await Self.frames(window, 10)
        guard let scroller = Self.scrollView(in: content.view) else {
            Issue.record("no scroll view in the transcript")
            return
        }
        await Self.wait(seconds: 10, in: window) {
            let blocks = Self.webHosts(in: scroller)
            return blocks.count == 4 && blocks.allSatisfy(\.isPainted)
        }
        let blocks = Self.webHosts(in: scroller)
        let described = Self.describe(blocks, window)
        Self.report("fresh-view", "\(described) {\(Self.renderer.census)}")
        #expect(blocks.count == 4, "\(blocks.count) bodies, not 4")
        #expect(blocks.allSatisfy { $0.bounds.height > 20 }, "a body fell to no height: \(described)")
        #expect(blocks.allSatisfy { $0.isPainted }, "a body never drew: \(described)")
    }

    // MARK: M5: what VoiceOver reads

    /// A math body is read as text before its web view draws (a row made off screen, as an accessibility walk makes
    /// it, or a row waiting on its text): markdown marks gone, a price kept, a link by its text and offered as an
    /// action, math in words with its source as the hint. Once drawn, the web view's own tree is read.
    @Test func aWebBodyIsReadAsTextUntilItsDrawingShows() async {
        let body = "**Deploy** costs $5 and $10 today. See [the docs](https://cmux.dev/docs) and run `make build`. "
            + "The ratio is $\\frac{a}{b}$, and \\$3 is off."
        let spoken = "Deploy costs $5 and $10 today. See the docs and run make build. The ratio is a over b, and $3 is off."
        await Self.withRig(rows: 30, "speech", item: { index, _ in
            var item = FeedListPlanTests.item("m\(index)", body + " (\(index))", ago: Double(index))
            item.tabID = "t\(index)"
            return item
        }) { rig in
            let table = rig.table
            // A row off screen, as XCTest's or VoiceOver's walk makes it: no web view, read as text.
            let walked = Self.accessibilityCell(table, IndexPath(row: 25, section: 1)).flatMap { Self.webHost(in: $0) }
            let label = walked?.accessibilityLabel
            let hint = walked?.accessibilityHint
            let actions = walked?.accessibilityCustomActions?.map(\.name) ?? []
            // A row on screen, drawn: the host steps aside for the web view's tree.
            let drawn = Self.onScreenCells(table).compactMap { Self.webHost(in: $0) }.first { $0.isPainted }
            let exposed = drawn.flatMap(Self.heldView).map { !$0.accessibilityElementsHidden } ?? false
            Self.report("speech", "label=\(label ?? "nil") hint=\(hint ?? "nil") actions=\(actions) walkedIsElement=\(walked?.isAccessibilityElement ?? false) drawnIsElement=\(drawn?.isAccessibilityElement ?? true) webTree=\(exposed)")
            #expect(walked?.isShowing == false, "the walked row holds a web view")
            #expect(walked?.isAccessibilityElement == true, "the walked row's body is not read")
            #expect(label == spoken + " (25)", "label: \(label ?? "nil")")
            #expect(hint == "\\frac{a}{b}", "hint: \(hint ?? "nil")")
            #expect(actions == ["the docs"], "actions: \(actions)")
            #expect(drawn != nil, "no row on screen drew")
            #expect(drawn?.isAccessibilityElement == false, "a drawn body still reads as text over its web view")
            #expect(exposed, "a drawn body's web view hides its accessibility tree")
        }
    }

    // MARK: L10: a row deleted with an animation

    /// A stack folding away deletes its older rows with an animation (they slide under the fold line): each keeps
    /// its drawing until it is gone, never its text stand-in.
    @Test func aMathRowDeletedWithAnAnimationKeepsItsDrawingUntilItIsGone() async {
        // m0 to m4 from one chat: m0 leads, its fold line stands for m1 to m4.
        // 24 events: 20 rows and a fold line standing for 4.
        await Self.withRig(rows: 24, "fold-out", item: { index, salt in
            var item = Self.mathItem(index, salt: salt)
            if index < 5 { item.tabID = "stack" }
            return item
        }, shown: 21) { rig in
            let table = rig.table, list = rig.list
            list.setStack(head: "m0", expanded: true)
            await Self.wait(seconds: 5, in: rig.window) { table.numberOfRows(inSection: 1) == 25 }
            await Self.settled(rig.window, list)
            let leaving = Self.onScreenCells(table).compactMap { cell -> (String, UITableViewCell, WebMarkdownUIView)? in
                guard let id = (cell as? FeedRowCell)?.layout?.key.item.id, ["m1", "m2", "m3", "m4"].contains(id),
                      let host = Self.webHost(in: cell), host.isPainted else { return nil }
                return (id, cell, host)
            }
            list.setStack(head: "m0", expanded: false)
            var lines: [String] = []
            var standIn: [String] = []
            var animatingFrames = 0
            for frame in 0 ..< 90 {
                rig.window.layoutIfNeeded()
                var states: [String] = []
                for (id, cell, host) in leaving {
                    let animating = cell.superview != nil && !cell.isHidden && table.indexPath(for: cell) == nil
                        && cell.frame.intersects(table.bounds) && (cell.layer.presentation()?.opacity ?? 1) > 0.01
                    guard animating else { states.append("\(id)=gone"); continue }
                    let state = host.isPainted ? "web" : host.isShowingFallback ? "text" : "none"
                    states.append("\(id)=\(state)")
                    if state != "web" { standIn.append("frame \(frame) \(id) \(state)") }
                }
                if states.contains(where: { !$0.hasSuffix("=gone") }) { animatingFrames += 1 }
                lines.append("frame=\(frame) \(states.joined(separator: " "))")
                if frame > 5, states.allSatisfy({ $0.hasSuffix("=gone") }) { break }
                await Self.frames(rig.window, 1)
            }
            Attachment.record(lines.joined(separator: "\n"), named: "webbound-fold-out-frames.txt")
            Self.report("fold-out", "leaving=\(leaving.map(\.0)) animatingFrames=\(animatingFrames) standIn=\(standIn.prefix(6))")
            #expect(!leaving.isEmpty, "no drawn row of the stack was on screen to fold away")
            #expect(animatingFrames > 0, "no row was caught animating out")
            #expect(standIn.isEmpty, "frames in which a row animating out showed its text or nothing: \(standIn.prefix(8))")
        }
    }
}

/// A transcript whose blocks start far below the screen, under a spacer a Show less shrinks.
@MainActor final class MovedTranscriptModel: ObservableObject {
    @Published var spacer: CGFloat = 3000
}

struct MovedTranscript: View {
    @ObservedObject var model: MovedTranscriptModel
    let tag: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Color.clear.frame(height: model.spacer)
                ForEach(0 ..< 14, id: \.self) { index in
                    MarkdownView(markdown: "Block \(index) (\(tag)): $y_{\(index)} = \\sqrt{\(index + 2)}$ and a few words after it.", margin: 16)
                }
            }
        }
    }
}
#endif

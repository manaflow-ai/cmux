#if os(iOS)
@testable import CmuxMobileDesign
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list's pull to refresh under the pull-down search drawer
/// (verify/pull-to-refresh.md). UIKit moves a list's `UIRefreshControl` into
/// the navigation bar behind a collapsible search drawer, where it fights the
/// field: drawn behind it while pulled, then the field jumps 60 pt down and
/// back up. The refresh must stay in the list, and do there what the system's
/// control does in a list (Mail, Aziz 2026-12-05): the rows rest in a 60 pt slot
/// under the turning wheel, never under it, and ride back up with it at the end.
/// Serialized: most cases run on real frames and time real holds (0.7 s after the lift, a 3 s wait for
/// the close), and run side by side on the main actor they starved each other's frames (the iPhone 16e
/// run of 2026-12-06: a 0.7 s hold read as 4.8 s).
///
/// Serialized is not enough beside the other `@MainActor` suites of CmuxMobileWorkspacesTests, which share the main
/// thread: in five whole-kit runs (T54) six different cases failed one run or another (the wheel still turning when a
/// 3 s wait ran out, "the refresh ended 186.0 s after the lift", "ended 5.12 s after the lift" against 0.6 s), and
/// cases that pass alone in under a second took 15 s, each 3 s wait running out. So the suite runs only in a run of
/// its own (`CMUX_KIT_MEASURED_ALONE=1`: each simulator run of the kit runs it after the rest, through
/// scripts/ci/ios_kit_measured_alone.py). No bound or wait changes.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                             "times real holds and frames on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
struct WorkspacesPullToRefreshTests {
    /// A refresh that runs until the test lets it finish.
    @MainActor
    final class Gate {
        private(set) var started = 0
        private var continuation: CheckedContinuation<Void, Never>?

        func run() async {
            started += 1
            await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    struct Host {
        let window: UIWindow
        let navigation: UINavigationController
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
    }

    /// The Workspaces tab's shape: an inline title over a search drawer that
    /// collapses on scroll, the list as the screen's content scroll view.
    private func host(refresh: @escaping () async -> Void) -> Host {
        let list = WorkspacesListController(control: WorkspacesListControl())
        let view = list.makeView()
        let screen = UIViewController()
        screen.navigationItem.title = "Workspaces"
        screen.navigationItem.largeTitleDisplayMode = .never
        screen.navigationItem.searchController = UISearchController(searchResultsController: nil)
        screen.navigationItem.hidesSearchBarWhenScrolling = true
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let navigation = UINavigationController(rootViewController: screen)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { _ in preconditionFailure("the empty list has no rows") },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: refresh
        )
        list.update(model: WorkspacesListModel(), actions: actions, animated: false, membershipKey: 0)
        window.layoutIfNeeded()
        return Host(window: window, navigation: navigation, list: list, view: view)
    }

    /// Yields to the main run loop (its display link draws the frames) until `done`, for at most 3 s.
    private func frames(until done: () -> Bool) async {
        let deadline = CACurrentMediaTime() + 3
        while !done(), CACurrentMediaTime() < deadline { await Task.yield() }
    }

    private func views(in root: UIView, where match: (UIView) -> Bool) -> [UIView] {
        (match(root) ? [root] : []) + root.subviews.flatMap { views(in: $0, where: match) }
    }

    private func isRefreshUI(_ view: UIView) -> Bool {
        view is UIRefreshControl || view.accessibilityIdentifier == "list.refresh"
    }

    @Test func theRefreshStaysInTheListNotBehindTheSearchDrawer() {
        let host = host(refresh: {})
        #expect(views(in: host.navigation.navigationBar, where: isRefreshUI).isEmpty,
                "the refresh is drawn in the navigation bar, behind the search field")
        #expect(views(in: host.view, where: isRefreshUI).count == 1)
        host.window.isHidden = true
    }

    private func wheel(in root: UIView) -> ListRefreshIndicator? {
        views(in: root, where: { $0.accessibilityIdentifier == "list.refresh" }).first as? ListRefreshIndicator
    }

    /// The wheel is all the refresh draws, as the system's: no glass, blur, fill or shadow behind
    /// its ticks (Aziz's recording, 2026-12-03: "a weird glass circle background somewhere behind
    /// the spinner", the first 0.25 s of every refresh).
    private func expectNoBackdrop(_ indicator: ListRefreshIndicator, _ moment: String,
                                  sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(indicator.subviews.isEmpty, "a view draws behind the wheel \(moment): \(indicator.subviews)",
                sourceLocation: sourceLocation)
        #expect(views(in: indicator, where: { $0 is UIVisualEffectView }).isEmpty, "glass or blur behind the wheel \(moment)",
                sourceLocation: sourceLocation)
        #expect(indicator.backgroundColor == nil || indicator.backgroundColor == .clear, "a fill behind the wheel \(moment)",
                sourceLocation: sourceLocation)
        #expect(indicator.layer.shadowOpacity == 0, "a shadow under the wheel \(moment)", sourceLocation: sourceLocation)
        #expect(indicator.layer.sublayers?.count == 1, "more than the wheel's layer \(moment)", sourceLocation: sourceLocation)
    }

    /// VoiceOver's refresh at the top of the list (no finger): the rows move down into the slot to
    /// show the wheel, which turns in the slot's middle with nothing behind it and never over a row,
    /// then the slot closes and the list is back where it was. A second request while one runs
    /// starts nothing.
    @Test func voiceOverRefreshOpensTheSlotUnderTheWheelThenClosesIt() async throws {
        let gate = Gate()
        let host = host(refresh: { await gate.run() })
        let inset = host.view.contentInset.top
        let offset = host.view.contentOffset.y
        #expect(host.view.accessibilityScroll(.up))
        await frames { gate.started == 1 && abs(host.view.contentInset.top - inset - ListPullToRefresh.slotHeight) < 0.5 }
        #expect(gate.started == 1)
        #expect(abs(host.view.contentInset.top - inset - ListPullToRefresh.slotHeight) < 0.5, "no slot opened above the rows")
        #expect(abs(host.view.contentOffset.y - (offset - ListPullToRefresh.slotHeight)) < 0.5,
                "the rows did not move down into the slot")
        let spinning = try #require(wheel(in: host.view))
        #expect(!spinning.isHidden)
        expectNoBackdrop(spinning, "while it turns")
        #expect(abs(spinning.center.y + ListPullToRefresh.slotHeight / 2) < 0.5, "the wheel is not in the slot's middle")
        #expect(spinning.frame.maxY <= 0.5, "the wheel reaches over the first row")
        _ = host.view.accessibilityScroll(.up)
        gate.finish()
        // The close's last frame puts the list at its top; the frames before it keep it a pixel above
        // (the slide's nudge), and the wheel can finish shrinking first (iPhone 16e: 2 px short).
        await frames {
            spinning.isHidden && abs(host.view.contentInset.top - inset) < 0.5
                && abs(host.view.contentOffset.y - offset) < 0.5
        }
        #expect(spinning.isHidden, "the wheel never went away")
        #expect(abs(host.view.contentInset.top - inset) < 0.5, "the slot stayed open")
        #expect(abs(host.view.contentOffset.y - offset) < 0.5, "the rows did not go back to the list's top")
        #expect(gate.started == 1)
        host.window.isHidden = true
    }

    /// A scroll view whose finger and coasting the test decides. `bar` is the height of the bars above
    /// it (navigation bar and search drawer), which UIKit adds to the content inset.
    final class FingerScrollView: UIScrollView {
        var fingerDown = false
        var coasting = false
        var bar: CGFloat = 0
        override var isDragging: Bool { fingerDown }
        override var isDecelerating: Bool { coasting }
        override var adjustedContentInset: UIEdgeInsets {
            var inset = super.adjustedContentInset
            inset.top += bar
            return inset
        }
    }

    /// A list under no bars (top inset 0) in a window. `armed`, when given, counts the arm haptic
    /// instead of playing it.
    private func fingerList(armed: (@MainActor () -> Void)? = nil, pacer: RefreshPacer = RefreshPacer(),
                            hold: Duration = ListPullToRefresh.holdAfterLift,
                            longest: Duration = ListPullToRefresh.longestHoldAfterLift,
                            refresh: @escaping () async -> Void) -> (UIWindow, FingerScrollView, ListPullToRefresh) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let list = FingerScrollView(frame: root.view.bounds)
        list.contentInsetAdjustmentBehavior = .never
        list.contentSize = CGSize(width: 402, height: 4000)
        root.view.addSubview(list)
        let control = ListPullToRefresh(scrollView: list, pacer: pacer, armed: armed, hold: hold, longest: longest, action: refresh)
        return (window, list, control)
    }

    /// The pull is the native wheel's: in the gap above the rows, behind them, with nothing behind
    /// it; past 186 pt it starts turning where it is, with no jump and still nothing behind it.
    @Test func thePullDrawsTheWheelInTheGapThenTurnsWhereItIs() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(refresh: { await gate.run() })
        list.fingerDown = true
        list.contentOffset.y = -40
        refresh.scrolled()
        let pulled = try #require(wheel(in: list))
        #expect(!pulled.isHidden)
        #expect(pulled.center.y == -20, "the wheel is not centred in a short gap")
        #expect(pulled.layer.zPosition == 0)
        expectNoBackdrop(pulled, "at the start of the pull")
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance - 1)
        refresh.scrolled()
        let before = pulled.center.y
        #expect(before == list.contentOffset.y + ListPullToRefresh.slotHeight / 2, "a long pull's wheel is not under the field")
        expectNoBackdrop(pulled, "at the threshold")
        #expect(gate.started == 0)
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 1)
        refresh.scrolled()
        await frames { gate.started == 1 }
        #expect(gate.started == 1)
        #expect(abs(pulled.center.y - before + 2) < 0.5, "the wheel jumped as the refresh started")
        expectNoBackdrop(pulled, "as the refresh starts")
        // The 0.25 s the glass took to come in, frame by frame: still nothing behind the wheel.
        let started = CACurrentMediaTime()
        while CACurrentMediaTime() - started < 0.4 {
            await Task.yield()
            expectNoBackdrop(pulled, "while the refresh starts")
        }
        gate.finish()
        await frames { pulled.isCollapsing }
        expectNoBackdrop(pulled, "while it shrinks away")
        await frames { pulled.isHidden }
        #expect(pulled.isHidden)
        expectNoBackdrop(pulled, "once it is gone")
        window.isHidden = true
    }

    /// A pull pulled back before the refresh distance (a cancelled pull): the ticks go with it,
    /// nothing turns, nothing draws behind them, and no refresh runs.
    @Test func aCancelledPullRefreshesNothingAndDrawsOnlyTicks() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(refresh: { await gate.run() })
        list.fingerDown = true
        for y in stride(from: -10, through: -(ListPullToRefresh.triggerDistance - 6), by: -16) {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        let pulled = try #require(wheel(in: list))
        #expect(pulled.shownTicks == 8)
        expectNoBackdrop(pulled, "near the threshold")
        list.fingerDown = false
        list.coasting = true
        for y in stride(from: -(ListPullToRefresh.triggerDistance - 6), through: 0, by: 20) {
            list.contentOffset.y = y
            refresh.scrolled()
            expectNoBackdrop(pulled, "springing back at \(y)")
        }
        list.contentOffset.y = 0
        refresh.scrolled()
        list.coasting = false
        await frames { false }
        #expect(gate.started == 0, "a pull short of the refresh distance refreshed")
        #expect(!refresh.isRefreshing)
        #expect(pulled.isHidden)
        window.isHidden = true
    }

    /// One pull, one refresh: a refresh that ends while the finger still holds the list past the
    /// refresh distance starts no second refresh and shows no ticks; letting go and pulling again
    /// refreshes again.
    @Test func onePullStartsOneRefresh() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(refresh: { await gate.run() })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        await frames { gate.started == 1 }
        #expect(gate.started == 1)
        let spinning = try #require(wheel(in: list))
        gate.finish()
        await frames { spinning.isHidden }
        #expect(spinning.isHidden)
        // Still held past the refresh distance, and moved a little.
        for y in [-(ListPullToRefresh.triggerDistance + 12), -(ListPullToRefresh.triggerDistance + 20)] {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        await frames { gate.started == 2 }
        #expect(gate.started == 1, "the same pull refreshed again")
        #expect(spinning.isHidden, "the wheel came back under the same pull")
        expectNoBackdrop(spinning, "after the refresh, under the same pull")
        // The finger lifts and the list springs back; the next pull refreshes.
        list.fingerDown = false
        list.contentOffset.y = 0
        refresh.scrolled()
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        await frames { gate.started == 2 }
        #expect(gate.started == 2, "a new pull did not refresh")
        expectNoBackdrop(spinning, "on the second refresh")
        gate.finish()
        await frames { spinning.isHidden }
        window.isHidden = true
    }

    /// The wheel's bottom and the first row's top (y = 0 in a list under no bars), in content
    /// coordinates: the gap between them, negative when the wheel is over the row.
    private func clearance(_ wheel: ListRefreshIndicator) -> CGFloat {
        -(wheel.center.y + ListRefreshIndicator.side / 2)
    }

    /// The UI tests' frame probe (DEBUG ledger) measures from the wheel down to the first row or
    /// header. A list layout stretches a section's background up over the pull (Workspaces': 1,700 pt
    /// above its first row); that is not a row, and the 2026-12-05 run read it as the wheel over one in
    /// every frame.
    @Test func theFrameProbeSkipsASectionBackgroundStretchedOverThePull() {
        let list = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let background = UICollectionReusableView(frame: CGRect(x: 0, y: -1_700, width: 390, height: 1_900))
        let header = UICollectionReusableView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        let row = UICollectionReusableView(frame: CGRect(x: 0, y: 44, width: 390, height: 60))
        [background, header, row].forEach(list.addSubview)
        let wheel = CGRect(x: 175, y: -50, width: 40, height: 40)
        #expect(ListPullToRefresh.clearance(below: wheel, in: list) == 10)
        // The 2026-12-03 wheel, 30 pt under the field over the rows: over the header by 30 pt.
        #expect(ListPullToRefresh.clearance(below: wheel.offsetBy(dx: 0, dy: 40), in: list) == -30)
        header.removeFromSuperview()
        #expect(ListPullToRefresh.clearance(below: wheel, in: list) == 54)
    }

    /// Aziz, 2026-12-05, comparing it with Mail: "our pull to refresh spinner overlays over the first
    /// list row a bit towards the end". The finger lifts mid-refresh: the gap it left becomes the
    /// list's top inset (the list sits at its top, so UIScrollView's bounce stops), and the rows
    /// spring up into the 60 pt slot, frame by frame, never under the wheel. When the refresh ends the
    /// slot closes, the rows and the wheel riding up together until the list is back at its top.
    @Test func theRowsRestInTheSlotUnderTheWheelThenRideUpWithIt() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), hold: .zero,
                                                 refresh: { await gate.run() })
        var clock: CFTimeInterval = 0
        refresh.steppedClock = { clock }
        list.fingerDown = true
        let pulled = ListPullToRefresh.triggerDistance + 10
        list.contentOffset.y = -pulled
        refresh.scrolled()
        await frames { gate.started == 1 }
        #expect(gate.started == 1)
        let spinning = try #require(wheel(in: list))
        // Held past the refresh distance: the wheel rides under the field, far above the rows.
        #expect(abs(spinning.center.y - (-pulled + ListPullToRefresh.slotHeight / 2)) < 0.5)
        list.fingerDown = false
        refresh.lifted()
        // The gap is the inset now, with the list at its top: the rows did not move.
        #expect(abs(list.contentInset.top - pulled) < 0.5)
        #expect(abs(list.contentOffset.y + pulled) < 0.5, "the rows jumped as the finger lifted")
        #expect(refresh.slideKind == .settle(velocity: 0))
        var tops: [CGFloat] = []
        while refresh.isSliding {
            clock += 1.0 / 60
            refresh.stepMotion()
            let top = -list.contentOffset.y
            tops.append(top)
            #expect(clearance(spinning) >= 9.5, "the wheel is over the first row at \(top) pt")
            #expect(list.contentInset.top >= ListPullToRefresh.slotHeight - 0.5, "the rows passed the slot")
            #expect(clock < 2, "the settle never ended")
            if clock >= 2 { break }
        }
        #expect(tops == tops.sorted(by: >), "the rows did not move up steadily into the slot: \(tops)")
        #expect(abs(list.contentInset.top - ListPullToRefresh.slotHeight) < 0.5, "the rows are not in the slot")
        #expect(abs(list.contentOffset.y + ListPullToRefresh.slotHeight) < 0.5)
        #expect(abs(spinning.center.y + ListPullToRefresh.slotHeight / 2) < 0.5, "the wheel is not in the slot's middle")
        #expect(refresh.isRefreshing)
        // The refresh ends: the slot closes over about a third of a second, slow at both ends.
        gate.finish()
        await frames { refresh.slideKind == .close }
        #expect(refresh.slideKind == .close, "the slot did not start to close")
        #expect(!refresh.isRefreshing)
        let start = clock
        var steps: [CGFloat] = []
        var last = ListPullToRefresh.slotHeight
        while refresh.isSliding {
            clock += 1.0 / 60
            refresh.stepMotion()
            let held = list.contentInset.top
            steps.append(last - held)
            last = held
            // At its top, or a pixel above it while the slot moves (never into its rows).
            #expect(list.contentOffset.y + held <= 0.001 && list.contentOffset.y + held >= -0.51, "the list left its top while the slot closed")
            if !spinning.isHidden { #expect(clearance(spinning) >= 9.5, "the wheel is over the first row at \(held) pt") }
            if clock - start > 1 { break }
        }
        let took = clock - start
        #expect(took > 0.25 && took < 0.35, "the slot closed in \(took) s")
        #expect(steps.first.map { $0 < 1.5 } == true, "the slot did not ease out of rest: \(steps)")
        #expect(steps.max().map { $0 > 3.5 } == true, "the slot never moved at speed: \(steps)")
        #expect(abs(list.contentInset.top) < 0.5, "the slot stayed open")
        #expect(abs(list.contentOffset.y) < 0.5)
        await frames { spinning.isHidden }
        #expect(spinning.isHidden)
        window.isHidden = true
    }

    /// The 2026-12-05 runs on Home's SwiftUI list: while the slot moved, the list was a fraction of a
    /// point into its rows, so the search drawer started to collapse; the bar's own correction moved
    /// the list a point with it, a point a step, and the slide stopped and dropped the rows into the
    /// slot in one frame (or the drawer shut). Now each frame of a slide keeps the list a pixel above
    /// its top on whole pixels, and a drawer that gives a point under it is pulled back, not followed.
    @Test func theSlideNeverScrollsIntoTheRowsAndPullsAGivingDrawerBackOpen() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), hold: .zero,
                                                 refresh: { await gate.run() })
        let bar: CGFloat = 170
        list.bar = bar
        var clock: CFTimeInterval = 0
        refresh.steppedClock = { clock }
        list.fingerDown = true
        let pulled = ListPullToRefresh.triggerDistance + 40
        list.contentOffset.y = -(bar + pulled)
        refresh.scrolled()
        await frames { gate.started == 1 }
        list.fingerDown = false
        refresh.lifted()
        let scale = max(list.traitCollection.displayScale, 1)
        var frame = 0
        while refresh.isSliding, frame < 120 {
            clock += 1.0 / 60
            frame += 1
            if frame == 4 {
                // The drawer gives a point; UIKit keeps the rows still, so the list moves with it.
                list.bar = bar - 1
                list.contentOffset.y += 1
            }
            refresh.stepMotion()
            let intoRows = list.contentOffset.y + list.adjustedContentInset.top
            #expect(intoRows <= 0.001, "frame \(frame): the list was \(intoRows) pt into its rows")
            let held = list.contentInset.top
            #expect(abs(held * scale - (held * scale).rounded()) < 0.001, "frame \(frame): the slot is \(held) pt, off the pixels")
            if frame >= 4, refresh.isSliding {
                // Pulled back to where the drawer was open, not followed down.
                #expect(abs(list.contentOffset.y + bar + held + 1 / scale) < 0.001, "frame \(frame): the slide followed the drawer down")
            }
        }
        #expect(frame > 4, "the slide ended before the drawer gave")
        #expect(!refresh.isSliding, "the slide never ended")
        #expect(abs(list.contentInset.top - ListPullToRefresh.slotHeight) < 0.001, "the rows are not in the slot")
        #expect(abs(list.contentOffset.y + bar + ListPullToRefresh.slotHeight) < 0.001, "the list is not at rest in the slot")
        gate.finish()
        await frames { !refresh.isRefreshing }
        window.isHidden = true
    }

    /// The connection banner over the list goes while the slot slides (Aziz's iPhone, 2026-12-21: a gap the
    /// banner's height, 52 pt, stayed between the search field and "Pinned"). A pull joins a read already
    /// out, so the read's answer takes "Updating…" away and closes the slot at the same moment. The slide
    /// kept the top it started with, the banner's room in it, and left the list resting that far below
    /// its top, where nothing brought it back.
    @Test(arguments: [1, 4, 10], [true, false])
    func aBannerThatGoesDuringASlideLeavesNoGap(goesAt: Int, closing: Bool) async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), hold: .zero,
                                                 refresh: { await gate.run() })
        defer { window.isHidden = true }
        let bar: CGFloat = 170
        list.bar = bar
        var banner = BannerContentInset()
        banner.apply(52, to: list, animated: false)
        #expect(list.contentOffset.y == -(bar + 52))
        var clock: CFTimeInterval = 0
        refresh.steppedClock = { clock }
        func slide(bannerGoesAt: Int?) {
            var frame = 0
            while refresh.isSliding, frame < 120 {
                clock += 1.0 / 60
                frame += 1
                if frame == bannerGoesAt { banner.apply(0, to: list, animated: false) }
                refresh.stepMotion()
            }
            #expect(!refresh.isSliding, "the slide never ended")
        }
        list.fingerDown = true
        list.contentOffset.y = -(bar + 52 + ListPullToRefresh.triggerDistance + 40)
        refresh.scrolled()
        await frames { gate.started == 1 }
        list.fingerDown = false
        refresh.lifted()
        slide(bannerGoesAt: closing ? nil : goesAt)
        gate.finish()
        await frames { refresh.isSliding }
        slide(bannerGoesAt: closing ? goesAt : nil)
        #expect(abs(list.contentInset.top) < 0.001, "the list keeps \(list.contentInset.top) pt of room")
        #expect(abs(list.contentOffset.y + bar) < 0.001, "the rows rest \(-bar - list.contentOffset.y) pt below the list's top")
    }

    /// Mail's hold (Aziz's recording, 2026-12-05): a reload that answers at once still keeps the rows
    /// resting under the turning wheel until ``ListPullToRefresh/holdAfterLift`` after the lift.
    @Test func anInstantReloadHoldsTheRowsInTheSlotForMailsHoldAfterTheLift() async throws {
        var refreshes = 0
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), refresh: { refreshes += 1 })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        list.fingerDown = false
        let lifted = CACurrentMediaTime()
        refresh.lifted()
        await frames { refreshes == 1 }
        let hold = ListPullToRefresh.holdAfterLift / .seconds(1)
        while CACurrentMediaTime() - lifted < hold - 0.05 {
            await Task.yield()
            #expect(refresh.isRefreshing, "the refresh ended \(CACurrentMediaTime() - lifted) s after the lift")
            if !refresh.isRefreshing { break }
        }
        await frames { !refresh.isRefreshing }
        let ended = CACurrentMediaTime() - lifted
        #expect(ended >= hold - 0.02 && ended < hold + 0.5, "the refresh ended \(ended) s after the lift")
        await frames { abs(list.contentInset.top) < 0.5 && !refresh.isSliding }
        #expect(abs(list.contentInset.top) < 0.5)
        window.isHidden = true
    }

    /// A read that never answers (Aziz's iPhone, 2026-12-05, Workspaces: "it also gets stuck on spinning every
    /// time"): the refresh still ends `longest` after the lift, the slot closes and the rows are back at the
    /// list's top; the read answering later starts nothing and opens nothing.
    @Test func aReadThatNeverAnswersEndsAtTheDeadlineAndTheSlotCloses() async throws {
        let gate = Gate()
        // Longer than the rows' settle into the slot (within a point about 0.5 s after the lift).
        let longest = 1.2
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), hold: .milliseconds(100),
                                                 longest: .milliseconds(1200), refresh: { await gate.run() })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        await frames { gate.started == 1 }
        list.fingerDown = false
        let lifted = CACurrentMediaTime()
        refresh.lifted()
        // In the slot, the hold over, the read still out: it still turns.
        await frames { abs(refresh.held - ListPullToRefresh.slotHeight) < 1 || !refresh.isRefreshing }
        let settled = CACurrentMediaTime() - lifted
        #expect(refresh.isRefreshing, "the refresh ended \(settled) s after the lift, before its deadline, the read still out")
        await frames { !refresh.isRefreshing }
        let ended = CACurrentMediaTime() - lifted
        #expect(!refresh.isRefreshing, "the wheel kept turning on a read that never answered")
        #expect(ended >= longest - 0.02 && ended < longest + 0.5, "the refresh ended \(ended) s after the lift")
        await frames { abs(list.contentInset.top) < 0.5 && !refresh.isSliding }
        #expect(abs(list.contentInset.top) < 0.5, "the slot stayed open")
        #expect(abs(list.contentOffset.y) < 0.5, "the rows did not go back to the list's top")
        let spinning = try #require(wheel(in: list))
        await frames { spinning.isHidden }
        #expect(spinning.isHidden, "the wheel stayed")
        // The read answers late: nothing turns again, no slot opens.
        gate.finish()
        for _ in 0..<20 { await Task.yield() }
        #expect(!refresh.isRefreshing)
        #expect(abs(list.contentInset.top) < 0.5, "a late answer opened the slot again")
        #expect(gate.started == 1)
        window.isHidden = true
    }

    /// A refresh that ends while the finger still holds the list (it never lifted) ends there, as
    /// UIKit's: the wheel shrinks away, no slot opens, and the lift lets the list spring to its top.
    @Test func aRefreshThatEndsUnderTheFingerOpensNoSlot() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), refresh: { await gate.run() })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        await frames { gate.started == 1 }
        gate.finish()
        await frames { !refresh.isRefreshing }
        #expect(!refresh.isRefreshing, "the refresh waited for the finger")
        list.fingerDown = false
        refresh.lifted()
        #expect(list.contentInset.top == 0, "a slot opened after the refresh ended")
        #expect(!refresh.isSliding)
        window.isHidden = true
    }

    /// Scrolled into the rows mid-refresh, the lift moves nothing: the slot joins the inset above the
    /// rows, out of sight, and closes there with no row moving.
    @Test func scrolledIntoTheRowsTheSlotMovesNothing() async throws {
        let gate = Gate()
        let (window, list, refresh) = fingerList(pacer: RefreshPacer(minimum: .zero), hold: .zero,
                                                 refresh: { await gate.run() })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        refresh.scrolled()
        await frames { gate.started == 1 }
        list.contentOffset.y = 300
        refresh.scrolled()
        list.fingerDown = false
        refresh.lifted()
        #expect(list.contentOffset.y == 300, "the lift moved the rows")
        #expect(abs(list.contentInset.top - ListPullToRefresh.slotHeight) < 0.5)
        #expect(!refresh.isSliding)
        gate.finish()
        await frames { !refresh.isRefreshing }
        #expect(list.contentOffset.y == 300, "the end moved the rows")
        #expect(abs(list.contentInset.top) < 0.5)
        window.isHidden = true
    }

    /// Aziz, 2026-12-04: "all swipe to refreshes should have some debouncing so that there's some
    /// haptic involved". The pull arms with one light impact as it crosses the refresh distance, as
    /// `UIRefreshControl`'s does: once per pull, however far the finger goes on, and again on the next pull.
    @Test func thePullArmsWithOneHapticPerPull() async throws {
        let gate = Gate()
        var haptics = 0
        let (window, list, refresh) = fingerList(armed: { haptics += 1 }, refresh: { await gate.run() })
        list.fingerDown = true
        for y in stride(from: -10, through: -(ListPullToRefresh.triggerDistance - 1), by: -12) {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        #expect(haptics == 0, "the pull played its haptic before the refresh distance")
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 1)
        refresh.scrolled()
        #expect(haptics == 1, "the pull crossed the refresh distance without its haptic")
        // Further, back and forth past the distance: still one.
        for y in [-(ListPullToRefresh.triggerDistance + 40), -(ListPullToRefresh.triggerDistance - 20), -(ListPullToRefresh.triggerDistance + 60)] {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        #expect(haptics == 1, "one pull played the haptic \(haptics) times")
        await frames { gate.started == 1 }
        gate.finish()
        let spinning = try #require(wheel(in: list))
        await frames { spinning.isHidden }
        // Held past the distance after the refresh ended: no second haptic (no second refresh).
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 70)
        refresh.scrolled()
        #expect(haptics == 1)
        // Let go, back at the top; the next pull arms again.
        list.fingerDown = false
        list.contentOffset.y = 0
        refresh.scrolled()
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 1)
        refresh.scrolled()
        #expect(haptics == 2, "the next pull played no haptic")
        await frames { gate.started == 2 }
        gate.finish()
        await frames { spinning.isHidden }
        window.isHidden = true
    }

    /// A pull let go short of the refresh distance plays nothing, as nothing refreshes.
    @Test func aCancelledPullPlaysNoHaptic() async {
        var haptics = 0
        var refreshes = 0
        let (window, list, refresh) = fingerList(armed: { haptics += 1 }, refresh: { refreshes += 1 })
        list.fingerDown = true
        for y in stride(from: -10, through: -(ListPullToRefresh.triggerDistance - 2), by: -8) {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        list.fingerDown = false
        for y in stride(from: -(ListPullToRefresh.triggerDistance - 2), through: 0, by: 20) {
            list.contentOffset.y = y
            refresh.scrolled()
        }
        await frames { false }
        #expect(haptics == 0)
        #expect(refreshes == 0)
        window.isHidden = true
    }

    /// VoiceOver's three-finger scroll refreshes with no haptic: the system's control plays its haptic
    /// for the finger's pull only.
    @Test func voiceOverRefreshPlaysNoHaptic() async throws {
        let gate = Gate()
        var haptics = 0
        let (window, list, refresh) = fingerList(armed: { haptics += 1 }, refresh: { await gate.run() })
        #expect(refresh.accessibilityRefresh())
        await frames { gate.started == 1 }
        #expect(gate.started == 1)
        #expect(haptics == 0, "VoiceOver's refresh played the pull's haptic")
        gate.finish()
        let spinning = try #require(wheel(in: list))
        await frames { spinning.isHidden }
        window.isHidden = true
    }

    /// A reload that answers at once still turns the wheel for the minimum before it shrinks away
    /// (it used to end the frame it started, so nothing showed the pull did anything).
    @Test func anInstantReloadStillTurnsTheWheelForTheMinimum() async throws {
        var refreshes = 0
        let (window, list, refresh) = fingerList(refresh: { refreshes += 1 })
        list.fingerDown = true
        list.contentOffset.y = -(ListPullToRefresh.triggerDistance + 10)
        let started = CACurrentMediaTime()
        refresh.scrolled()
        await frames { refreshes == 1 }
        #expect(refreshes == 1)
        let spinning = try #require(wheel(in: list))
        // Still turning well after the reload answered.
        let minimum = RefreshPacer.minimumVisible / .seconds(1)
        while CACurrentMediaTime() - started < minimum - 0.1 {
            await Task.yield()
            #expect(refresh.isRefreshing, "the wheel stopped \(CACurrentMediaTime() - started) s in, before its minimum")
            #expect(!spinning.isCollapsing)
            if !refresh.isRefreshing { break }
        }
        await frames { !refresh.isRefreshing }
        let ended = CACurrentMediaTime() - started
        #expect(ended >= minimum - 0.02, "the refresh ended after \(ended) s, under its \(minimum) s minimum")
        await frames { spinning.isHidden }
        #expect(spinning.isHidden)
        window.isHidden = true
    }

    @Test func thePullFillsTheWheelThenRefreshesAtTheNativeDistance() {
        #expect(ListPullToRefresh.Pull(distance: 0).ticks == 0)
        #expect(ListPullToRefresh.Pull(distance: -40).ticks == 0)
        #expect(ListPullToRefresh.Pull(distance: 20).ticks == 1)
        let ticks = stride(from: 0, through: 200, by: 2).map { ListPullToRefresh.Pull(distance: CGFloat($0)).ticks }
        #expect(ticks == ticks.sorted(), "the wheel only fills as the pull grows")
        #expect(ListPullToRefresh.Pull(distance: ListPullToRefresh.triggerDistance - 30).ticks == 8)
        #expect(!ListPullToRefresh.Pull(distance: ListPullToRefresh.triggerDistance - 1).triggers)
        #expect(ListPullToRefresh.Pull(distance: ListPullToRefresh.triggerDistance).triggers)
    }
}
#endif

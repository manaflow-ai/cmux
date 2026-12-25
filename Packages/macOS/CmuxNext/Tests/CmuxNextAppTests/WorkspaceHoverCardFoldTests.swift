import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeups
import Testing

/// Lawrence 2026-11-17 (msg 38370, a recording of a sidebar workspace card's Show details and Hide details): "fix
/// jank like shadows stuff". Frame by frame, the card resized under a mask over a card laid out at the larger size:
/// the moving edge had no rim and square-cut corners, the shadow ran on springs of its own and was redrawn when the
/// card settled, and Hide details dropped the rows at once while an empty card and its shadow folded after them.
/// Now the card's surface (its rim and shadow with it) is drawn at the size the resize is at, and Hide details keeps
/// the rows laid out under the folding edge until the fold ends.
@MainActor @Suite(.serialized, .closesItsWindows) struct WorkspaceHoverCardFoldTests {
    private struct Fixture {
        let parent: NSWindow
        let panel: HoverCardPanel
        let card: WorkspaceHoverCardView
        var host: PopupHostView { panel.contentView as! PopupHostView } // swiftlint:disable:this force_cast

        /// The card's surface in the window, and the shape its shadow is cast from.
        var surface: CGRect { host.card.frame }
        var shadowShape: CGRect { host.shadowLayer.shadowPath?.boundingBoxOfPath ?? .null }
        /// The size the resize in flight shows now (the card's rest size when none runs).
        var shown: CGSize { panel.presentedSize.size }

        func tearDown() {
            panel.closeAfterTest()
            parent.close()
        }
    }

    private static func fixture() throws -> Fixture {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        let card = WorkspaceHoverCardView()
        card.configure(WorkspaceHoverCardFixture.content, now: WorkspaceHoverCardFixture.now)
        card.configureTabs(title: WorkspaceHoverCardFixture.title, tabs: Array(WorkspaceHoverCardFixture.tabs.prefix(2)),
                           now: WorkspaceHoverCardFixture.now)
        let panel = HoverCardPanel()
        card.onDetailsChanged = { [weak panel] in panel?.refit(animated: true) }
        let row = CGRect(x: parent.frame.minX, y: parent.frame.maxY - 80, width: parent.frame.width, height: 30)
        panel.present(body: card, anchor: row, placement: .besideRow, parent: parent, themeAnchor: nil, sliding: false, applyTheme: {})
        try #require(panel.isShowingCard, "the card did not show")
        try #require(!card.detailsToggle.isHidden, "the fixture's card has no Show details")
        return Fixture(parent: parent, panel: panel, card: card)
    }

    /// Presses Show details or Hide details and delivers the card window's next frame, whose start runs the press.
    private static func press(_ f: Fixture) {
        f.card.detailsToggle.performClick(nil)
        FrameScheduler.forWindow(f.panel).frameDidFire()
    }

    /// Ends the resize in flight where it was going (the window's clock would after its last frame).
    private static func settle(_ panel: HoverCardPanel) {
        guard let generation = panel.activeMorph?.generation else { return }
        panel.finishMorph(generation)
    }

    @Test func showDetailsGrowsTheCardsRealSurfaceAndItsShadowTogether() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        let collapsed = f.surface.size

        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Show details did not resize the card on its spring")
        // The first frame shows the card at the size it had: its surface (so its rim and corners) is that size,
        // not a larger card cut by a mask whose moving edge has no rim.
        #expect(f.panel.glass.layer?.mask == nil, "the card resizes under a mask that cuts its rim and corners off the moving edge")
        #expect(abs(f.surface.height - f.shown.height) < 0.5 && abs(f.surface.width - f.shown.width) < 0.5,
                "the card's surface is \(f.surface.size) while the resize shows \(f.shown)")
        #expect(abs(f.surface.height - collapsed.height) < 0.5, "the card jumped to \(f.surface.height) pt on Show details, from \(collapsed.height)")
        #expect(f.shadowShape == f.surface, "the shadow is cast from \(f.shadowShape), not the card's surface \(f.surface)")

        Self.settle(f.panel)
        #expect(f.surface.height > collapsed.height + 20, "Show details did not grow the card (\(f.surface.height) pt)")
        #expect(f.shadowShape == f.surface, "at rest the shadow is cast from \(f.shadowShape), not the card \(f.surface)")
    }

    @Test func hideDetailsFoldsTheCardOverItsRowsNotAnEmptyCard() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        Self.press(f)
        Self.settle(f.panel)
        let expanded = f.surface.size
        let expandedBody = f.card.frame.size

        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Hide details did not fold the card on its spring")
        // The card starts folding from its expanded size with the rows it showed still laid out under it.
        #expect(abs(f.surface.height - expanded.height) < 0.5, "the card's surface is \(f.surface.height) pt as the fold starts, not \(expanded.height)")
        #expect(abs(f.card.frame.height - expandedBody.height) < 0.5,
                "the rows went at once (\(f.card.frame.height) pt of content in a \(f.surface.height) pt card): an empty card folds after them")
        #expect(f.shadowShape == f.surface, "the shadow is cast from \(f.shadowShape), not the folding card \(f.surface)")
        #expect(f.card.detailsToggle.title == Strings.showDetails, "the toggle does not say Show details at once")

        Self.settle(f.panel)
        #expect(f.surface.height < expanded.height - 20, "Hide details did not fold the card (\(f.surface.height) pt)")
        #expect(abs(f.card.frame.height - f.surface.height) < 0.5, "after the fold the content is \(f.card.frame.height) pt in a \(f.surface.height) pt card")
        #expect(f.shadowShape == f.surface)
    }

    /// The sizes the card's surface takes and the window resizes it makes while `body` runs.
    private static func sizes(of f: Fixture, during body: () -> Void) -> (surface: [CGSize], windowResizes: Int) {
        var surface: [CGSize] = []
        var resizes = 0
        f.host.card.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        let a = center.addObserver(forName: NSView.frameDidChangeNotification, object: f.host.card, queue: nil) { _ in
            MainActor.assumeIsolated { if surface.last != f.host.card.frame.size { surface.append(f.host.card.frame.size) } }
        }
        let b = center.addObserver(forName: NSWindow.didResizeNotification, object: f.panel, queue: nil) { _ in resizes += 1 }
        body()
        center.removeObserver(a)
        center.removeObserver(b)
        return (surface, resizes)
    }

    /// Lawrence 2026-11-18 (msg 38370 follow-up): the press of Show details or Hide details was one late frame
    /// on 36 to 37 of 40 presses (cmux-lawrence-2, 120 Hz): the press laid the card and its glass out at sizes it
    /// never showed. Hide details set the window to the small rest frame, laid it out, then set it back to the
    /// fold's larger frame; Show details laid the card out at the full larger size, then again at the size it grows
    /// from. The press lays the card out once, at the size its first frame shows.
    @Test func pressingDetailsLaysTheCardOutOnlyAtTheSizeItShows() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }

        let show = Self.sizes(of: f) { Self.press(f) }
        try #require(f.panel.activeMorph != nil)
        #expect(show.surface.allSatisfy { abs($0.height - f.shown.height) < 0.5 && abs($0.width - f.shown.width) < 0.5 },
                "Show details laid the card out at \(show.surface) before showing it at \(f.shown)")
        #expect(show.windowResizes <= 1, "Show details resized the card's window \(show.windowResizes) times")
        Self.settle(f.panel)

        let hide = Self.sizes(of: f) { Self.press(f) }
        try #require(f.panel.activeMorph != nil)
        #expect(hide.surface.allSatisfy { abs($0.height - f.shown.height) < 0.5 && abs($0.width - f.shown.width) < 0.5 },
                "Hide details laid the card out at \(hide.surface) before showing it at \(f.shown)")
        #expect(hide.windowResizes == 0, "Hide details resized the card's window \(hide.windowResizes) times: the fold holds the frame it had")
    }

    /// Lawrence 2026-11-18 (msg 38370 follow-up): the press of Show details or Hide details skipped a display frame
    /// on 36 to 37 of 40 presses (cmux-lawrence-2, 120 Hz): the card's layout, measure and first resize frame ran in
    /// the press, at any point of a frame, and crossed its end. The press now runs at the start of the card window's
    /// next frame, where that work fits; the press itself changes nothing.
    @Test func aDetailsPressRunsAtTheStartOfTheNextFrameNotInThePress() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        let collapsed = f.surface.size

        f.card.detailsToggle.performClick(nil)
        #expect(f.panel.activeMorph == nil, "Show details resized the card inside the press")
        #expect(!f.card.isDetailsExpanded && f.surface.size == collapsed, "Show details changed the card inside the press")
        FrameScheduler.forWindow(f.panel).frameDidFire()
        #expect(f.card.isDetailsExpanded, "the next frame did not run the press")
        #expect(f.panel.activeMorph != nil, "the next frame did not start the card's resize")
        Self.settle(f.panel)

        // Two presses before one frame: the card stays as it is.
        let expanded = f.surface.size
        f.card.detailsToggle.performClick(nil)
        f.card.detailsToggle.performClick(nil)
        FrameScheduler.forWindow(f.panel).frameDidFire()
        #expect(f.card.isDetailsExpanded && f.panel.activeMorph == nil && f.surface.size == expanded)
    }

    /// Lawrence 2026-11-18 (msg 38370 follow-up): a details press was 4 to 5 ms of main-thread work on cmux-lawrence-2,
    /// 58% of it the measure's temporary layout engine (`fittingSize`); Hide details hid its rows and showed them again
    /// for the fold, and the chevron's image was made again on each press. A press now resizes the card from the sizes
    /// it measured while it rested, keeps Hide details' rows laid out from the press, and reuses the chevron's images.
    @Test func aDetailsPressMeasuresNothingAndRemakesNothing() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        Self.settle(f.panel)
        f.card.prepareSizes()
        let collapsedChevron = f.card.detailsToggle.shownChevron
        var measures = (f.panel.contentMeasures, f.card.selfMeasures)

        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Show details did not resize the card")
        #expect(f.panel.contentMeasures == measures.0, "Show details measured the card's content in the panel")
        #expect(f.card.selfMeasures == measures.1, "Show details measured the card in the press")
        Self.settle(f.panel)
        f.card.prepareSizes()
        measures = (f.panel.contentMeasures, f.card.selfMeasures)
        let hidings = f.card.detailRowsHidings

        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Hide details did not fold the card")
        #expect(f.panel.contentMeasures == measures.0, "Hide details measured the card's content in the panel")
        #expect(f.card.selfMeasures == measures.1, "Hide details measured the card in the press")
        #expect(f.card.detailRowsHidings == hidings, "Hide details hid its rows in the press and showed them again for the fold")
        Self.settle(f.panel)
        #expect(f.card.detailRowsHidings == hidings + 1, "the fold's end did not take the rows")
        #expect(f.card.detailsToggle.shownChevron === collapsedChevron, "the chevron's image was made again")
    }

    /// The size the card reports is the size a measure gives, in both details states and after its content changes,
    /// and the card rests at it.
    @Test func theCardsReportedSizeIsItsMeasuredSize() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        Self.settle(f.panel)
        f.card.prepareSizes()
        #expect(f.card.reportedFittingSize == f.card.fittingSize, "collapsed: the card reports \(String(describing: f.card.reportedFittingSize)), a measure gives \(f.card.fittingSize)")
        Self.press(f)
        Self.settle(f.panel)
        f.card.prepareSizes()
        #expect(f.card.reportedFittingSize == f.card.fittingSize, "expanded: the card reports \(String(describing: f.card.reportedFittingSize)), a measure gives \(f.card.fittingSize)")
        #expect(f.surface.size == f.card.fittingSize, "the card rests at \(f.surface.size), its measure is \(f.card.fittingSize)")
        // What the card shows changes: the size it reports follows.
        var content = WorkspaceHoverCardFixture.content
        content.facts += [.init(icon: .folder, text: "a second fact, long enough to widen the card's text a little", kind: "folder")]
        f.card.configure(content, now: WorkspaceHoverCardFixture.now)
        #expect(f.card.reportedFittingSize == f.card.fittingSize, "after a content change the card reports \(String(describing: f.card.reportedFittingSize)), a measure gives \(f.card.fittingSize)")
    }

    @Test func underReduceMotionDetailsChangeTheCardAtOnce() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.fixture()
        defer { f.tearDown() }
        let collapsed = f.surface.size
        Self.press(f)
        #expect(f.panel.activeMorph == nil)
        #expect(f.surface.height > collapsed.height + 20)
        Self.press(f)
        #expect(f.panel.activeMorph == nil)
        #expect(abs(f.surface.height - collapsed.height) < 0.5)
        #expect(abs(f.card.frame.height - f.surface.height) < 0.5)
    }

    /// Builds a card with tall details (running status, multiple facts, and a 20-entry timeline)
    /// positioned on a lower-middle row so expanding details exceeds the vertical room below it.
    private static func tallDetailsFixture(rowTopOffsetFromBottom: CGFloat = 380) throws -> Fixture {
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 640), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        let facts: [WorkspaceHoverCardContent.Fact] = [
            .init(icon: .folder, text: "~/Projects/cmux/feat-cmux-next-nightlies", kind: "folder"),
            .init(icon: .terminal, text: "feat-cmux-next · 12 commits ahead", kind: "branch"),
            .init(icon: .agentChat, text: "Model: claude-opus-4-6 · Context: 148k / 200k", kind: "model"),
            .init(icon: .agentChat, text: "3 subagents running · cleanup-nightlies, verify-ci, prune-dmg", kind: "work"),
            .init(icon: .agentChat, text: "Inspecting nightly artifacts and cleaning stale builds across the fleet", kind: "reply", isPreview: true),
        ]
        let timeline = (0..<20).map { i in
            SidebarTimelineEntry(kind: i % 2 == 0 ? .prompt : .finished,
                                 date: WorkspaceHoverCardFixture.now.addingTimeInterval(-Double(i) * 90),
                                 text: "Turn \(i): clean up feat-cmux-next nightlies and verify release pipeline")
        }
        let content = WorkspaceHoverCardContent(
            title: "Clean Up Feat-Cmux-Next Nightlies",
            icon: .agentChat,
            age: "4m",
            facts: facts,
            activity: .working,
            activitySince: WorkspaceHoverCardFixture.ago(4),
            timeline: timeline,
            stats: "Prompts: 14 · Worked 28m"
        )
        let card = WorkspaceHoverCardView()
        card.configure(content, now: WorkspaceHoverCardFixture.now)
        card.configureTabs(title: "Clean Up Feat-Cmux-Next Nightlies",
                           tabs: Array(WorkspaceHoverCardFixture.tabs.prefix(4)),
                           now: WorkspaceHoverCardFixture.now)
        let panel = HoverCardPanel()
        card.onDetailsChanged = { [weak panel] in panel?.refit(animated: true) }
        let row = CGRect(x: parent.frame.minX, y: parent.frame.minY + rowTopOffsetFromBottom - 30,
                         width: parent.frame.width, height: 30)
        panel.present(body: card, anchor: row, placement: .besideRow, parent: parent, themeAnchor: nil, sliding: false, applyTheme: {})
        try #require(panel.isShowingCard, "the card did not show")
        try #require(!card.detailsToggle.isHidden, "the tall fixture has no Show details")
        return Fixture(parent: parent, panel: panel, card: card)
    }

    private static func toggleScreenTop(_ f: Fixture) -> CGFloat {
        f.panel.glass.layoutSubtreeIfNeeded()
        let toggle = f.card.detailsToggle
        return f.panel.convertToScreen(toggle.convert(toggle.bounds, to: nil)).maxY
    }

    /// Leo 2026-12-17: "whenever i hover on the side, clicking show details does a layout shift on
    /// the preview thing". Expanding a tall details section must keep the card's top edge and the
    /// Show/Hide details toggle pinned (0 pt upward jump), grow downward into available space below,
    /// scroll inside when taller than the remaining viewport, and collapse cleanly on Hide details
    /// without shifting or leaving faded detail overflow.
    @Test func showDetailsPinsTopAndToggleScrollsInsideAndHideCollapsesCleanly() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.tallDetailsFixture(rowTopOffsetFromBottom: 380)
        defer { f.tearDown() }
        let collapsedFrame = f.panel.cardFrame
        let collapsedToggleTop = Self.toggleScreenTop(f)

        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Show details did not animate expansion")
        #expect(abs(f.panel.cardFrame.maxY - collapsedFrame.maxY) <= 0.5,
                "Show details jumped top from \(collapsedFrame.maxY) to \(f.panel.cardFrame.maxY)")

        Self.settle(f.panel)
        f.panel.glass.layoutSubtreeIfNeeded()
        let expandedFrame = f.panel.cardFrame
        let expandedToggleTop = Self.toggleScreenTop(f)
        #expect(abs(expandedFrame.maxY - collapsedFrame.maxY) <= 0.5,
                "Show details shifted card top from \(collapsedFrame.maxY) to \(expandedFrame.maxY)")
        #expect(abs(expandedToggleTop - collapsedToggleTop) <= 0.5,
                "Show details yanked toggle from y=\(collapsedToggleTop) to y=\(expandedToggleTop)")
        #expect(expandedFrame.height > collapsedFrame.height + 20, "Show details did not expand downward")
        #expect(expandedFrame.minY >= f.parent.frame.minY - 0.5,
                "expanded card spilled below parent window: \(expandedFrame.minY) < \(f.parent.frame.minY)")

        // The tall details exceed the remaining space below the pinned top, so the details scroll view overflows and scrolls.
        let scrollView = try #require(f.card.detailsScrollView, "shipped workspace card has no details scroll view")
        let document = try #require(scrollView.documentView)
        #expect(document.frame.height > scrollView.contentView.bounds.height + 1,
                "expected details to overflow and scroll (doc=\(document.frame.height), clip=\(scrollView.contentView.bounds.height))")
        let scrollScreen = f.panel.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
        let topPoint = CGPoint(x: scrollScreen.midX, y: scrollScreen.maxY - 8)
        let cgEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))
        let wheel = try #require(NSEvent(cgEvent: cgEvent))
        #expect(f.panel.scrollCard(with: wheel, at: topPoint))
        #expect(scrollView.contentView.bounds.origin.y > 0, "details scroll view did not scroll on wheel input")

        // Hide details collapses back to the exact collapsed height with 0 pt vertical shift and no stale visible overflow.
        Self.press(f)
        try #require(f.panel.activeMorph != nil, "Hide details did not fold the card")
        #expect(abs(f.panel.cardFrame.maxY - collapsedFrame.maxY) <= 0.5,
                "Hide details shifted card top from \(collapsedFrame.maxY) to \(f.panel.cardFrame.maxY)")
        Self.settle(f.panel)
        f.panel.glass.layoutSubtreeIfNeeded()
        #expect(abs(f.panel.cardFrame.maxY - collapsedFrame.maxY) <= 0.5,
                "after Hide details card top shifted from \(collapsedFrame.maxY) to \(f.panel.cardFrame.maxY)")
        #expect(abs(f.panel.cardFrame.height - collapsedFrame.height) <= 0.5,
                "after Hide details card height is \(f.panel.cardFrame.height), expected \(collapsedFrame.height)")
        #expect(abs(f.card.frame.height - f.surface.height) <= 0.5)
        #expect(scrollView.isHiddenOrHasHiddenAncestor, "details container stayed visible after Hide details settled")
        #expect(scrollView.contentView.bounds.origin.y == 0, "details scroll offset was not reset on collapse")
    }

    /// Pressing Hide details mid-expansion retargets smoothly in place because the card's top edge
    /// stayed pinned during expansion.
    @Test func pressingHideDetailsMidExpansionRetargetsWithoutDroppingRowsPrematurely() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.tallDetailsFixture(rowTopOffsetFromBottom: 380)
        defer { f.tearDown() }
        let collapsedFrame = f.panel.cardFrame

        Self.press(f)
        try #require(f.panel.activeMorph != nil)
        // Advance a couple frames so the card is mid-expansion, then press Hide details.
        _ = f.panel.activeMorph?.motionStep(1.0 / 60.0)
        _ = f.panel.activeMorph?.motionStep(1.0 / 60.0)
        Self.press(f)
        #expect(f.panel.pendingRefit == nil, "Hide details mid-expansion deferred instead of retargeting in place")
        Self.settle(f.panel)
        #expect(abs(f.panel.cardFrame.maxY - collapsedFrame.maxY) <= 0.5)
        #expect(abs(f.panel.cardFrame.height - collapsedFrame.height) <= 0.5)
    }

    /// Hovering a shorter workspace card right after a taller workspace (both after Hide details
    /// settles and mid-fold) resizes tightly to the shorter card on the first frame with zero blank
    /// bottom tail below Show details.
    @Test func switchingToAShorterWorkspaceCardHasZeroBlankBottomTail() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let f = try Self.tallDetailsFixture(rowTopOffsetFromBottom: 380)
        defer { f.tearDown() }
        var clock: CFTimeInterval = 1_000
        f.panel.now = { clock }

        // Expand then start folding Hide details on the tall workspace (also verify mid-fold switch).
        Self.press(f)
        Self.settle(f.panel)
        Self.press(f)
        try #require(f.panel.activeMorph != nil, "expected Hide details fold to be active")

        // Advance past sweepInterval so present() does not take the fast-sweep path.
        clock += HoverCardTiming.sweepInterval.hoverCardSeconds + 1

        // Reconfigure the reused body for a shorter workspace ("Permission modes and attachment search").
        f.card.resetDetails()
        let shortContent = WorkspaceHoverCardContent(
            title: "Permission modes and attachment search",
            icon: .agentChat,
            age: "1m",
            facts: [.init(icon: .folder, text: "~/Projects/cmux", kind: "folder")]
        )
        f.card.configure(shortContent, now: WorkspaceHoverCardFixture.now)
        f.card.configureTabs(title: "Permission modes and attachment search",
                             tabs: [SidebarTab(id: TabID("short-1"), title: "Permission modes and attachment search", kind: .agentChat)],
                             now: WorkspaceHoverCardFixture.now)
        f.card.configurePaneShape(nil, tabs: [])

        func say(_ s: String) { print("PROBE2 " + s) }
        say("screens \(NSScreen.screens.count) parentScreen \(f.parent.screen != nil) card \(f.card.frame) fitting \(f.card.fittingSize) morph \(f.panel.activeMorph != nil)")
        func walk(_ v: NSView, _ d: Int) {
            guard d < 4 else { return }
            say(String(repeating: " ", count: d) + "\(type(of: v)) hidden \(v.isHidden) frame \(v.frame) fitting \(v.fittingSize) intrinsic \(v.intrinsicContentSize) mask \(v.translatesAutoresizingMaskIntoConstraints)")
            for c in v.constraints where c.firstAttribute == .height || c.firstAttribute == .bottom || c.firstAttribute == .top {
                say(String(repeating: " ", count: d) + "  c \(c)")
            }
            if let st = v as? NSStackView { say(String(repeating: " ", count: d) + "  detached \(st.detachedViews.count) of \(st.arrangedSubviews.count) detaches \(st.detachesHiddenViews)") }
            for s in v.subviews { walk(s, d + 1) }
        }
        walk(f.card, 0)
        for c in f.card.constraintsAffectingLayout(for: .vertical) { say("affects \(c)") }
        f.card.needsUpdateConstraints = true; f.card.updateConstraintsForSubtreeIfNeeded()
        say("after update fitting \(f.card.fittingSize)")
        f.card.layoutSubtreeIfNeeded(); say("after layout fitting \(f.card.fittingSize)")
        let expectedShortHeight = try #require(f.card.reportedFittingSize).height
        let nextRow = CGRect(x: f.parent.frame.minX, y: f.parent.frame.minY + 460, width: f.parent.frame.width, height: 30)
        f.panel.present(body: f.card, anchor: nextRow, placement: .besideRow, parent: f.parent, themeAnchor: nil, sliding: true, applyTheme: {})
        f.panel.glass.layoutSubtreeIfNeeded()

        #expect(f.panel.activeMorph == nil, "switching to a shorter workspace kept a tall shrink morph (blank bottom tail)")
        #expect(abs(f.surface.height - expectedShortHeight) <= 1,
                "shorter workspace surface kept stale height \(f.surface.height), expected \(expectedShortHeight)")
        #expect(abs(f.card.frame.height - f.surface.height) <= 1,
                "shorter workspace body height \(f.card.frame.height) != surface height \(f.surface.height)")
        // Verify Show details sits tightly at the bottom of the card with no blank tail beneath it.
        let toggleInCard = f.card.convert(f.card.detailsToggle.bounds, from: f.card.detailsToggle)
        let tailBelowToggle = f.card.isFlipped ? (f.card.bounds.maxY - toggleInCard.maxY) : toggleInCard.minY
        #expect(tailBelowToggle <= WorkspaceHoverCardView.tokens.padding + 1,
                "blank space of \(tailBelowToggle) pt left below Show details on shorter workspace card")
    }
}

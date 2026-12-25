import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

/// user, 2026-12-08: a workspace group's arrow sometimes faces up; it should only ever face right or down.
///
/// Seen on screen in a built app: an open group held in a drag showed its arrow pointing up on the lifted card for
/// as long as it was held. The chevron chose the sign of its quarter turn from the layers above its glyph at the
/// moment it was told its state, and AppKit links a new view's layers into the window's tree only in the window's
/// display pass, so a header configured before that pass read a tree that was not the one it is drawn in.
///
/// Each test builds a real sidebar in a window, runs the window's frames as its display cycle does and reads every
/// group header's arrow ON SCREEN (`GroupChevronScreenReading`): the glyph's nose carried through every layer up to
/// the window's root, and in two tests the ink of AppKit's own picture of the window. Closed points right and open
/// points down, at rest, in every situation; a turn sweeps only the quarter between them.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupChevronDirectionTests {
    static let first = GroupID("dir-first"), shut = GroupID("dir-shut"), last = GroupID("dir-last")
    static let size = NSSize(width: 260, height: 700)

    struct Harness {
        let sidebar: SidebarView
        let window: NSWindow
        var list: SidebarListView { sidebar.list }
        var model: SidebarModel { sidebar.list.model }
    }

    static func workspace(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    static func group(_ id: GroupID, collapsed: Bool, members: Int = 3) -> SidebarNode {
        SidebarNode.group(SidebarGroup(id: id, name: id.rawValue, color: .blue, isCollapsed: collapsed,
                                       workspaces: (0..<members).map { workspace("\(id.rawValue)-\($0)") }))
    }

    static func loose(_ count: Int, _ prefix: String = "dir-loose") -> [SidebarNode] {
        (0..<count).map { SidebarNode.workspace(workspace("\(prefix)-\($0)")) }
    }

    /// An open group, a closed one and another open one, then four loose rows.
    static func nodes() -> [SidebarNode] {
        [group(first, collapsed: false), group(shut, collapsed: true), group(last, collapsed: false)] + loose(4)
    }

    static func sections(_ nodes: [SidebarNode]) -> [SidebarSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes)]
    }

    /// A sidebar listing `nodes` in a window that is never shown (the test lane has no display). With
    /// `beforeItsWindow`, the sidebar's rows are first made, configured and laid out with no window holding them (a
    /// sidebar built ahead of its window), `beforeItsWindow` runs on it there, and then the window takes it.
    static func make(_ nodes: [SidebarNode] = GroupChevronDirectionTests.nodes(),
                     beforeItsWindow: ((SidebarView) throws -> Void)? = nil) throws -> Harness {
        _ = NSApplication.shared
        let sidebar = SidebarView(model: SidebarModel(sections: sections(nodes)), design: DesignSettings())
        let whole = NSRect(origin: .zero, size: size)
        sidebar.frame = whole
        if let beforeItsWindow {
            sidebar.renderNow()
            sidebar.layoutSubtreeIfNeeded()
            sidebar.list.reload(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            try beforeItsWindow(sidebar)
        }
        let window = NSWindow(contentRect: whole, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = whole
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return Harness(sidebar: sidebar, window: window)
    }

    /// One frame of the window as its display cycle runs it: layout, then the display pass, which links the layers of
    /// the views added since the last one into the window's tree, then the commit.
    static func runFrame(_ window: NSWindow) {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// Reads every group header `root` draws (default: the window's whole content, so the list's rows and a lifted
    /// card's): each arrow points right when its group is closed and down when it is open, on screen. `picture`
    /// reads the ink of AppKit's own picture of the window too. Returns the headers read.
    @discardableResult
    static func expectRightOrDown(_ h: Harness, _ when: String, in root: NSView? = nil, picture: Bool = false,
                                  sourceLocation: SourceLocation = #_sourceLocation) throws -> [GroupHeaderRowView] {
        let top = try #require(root ?? h.window.contentView, "the window has no content view", sourceLocation: sourceLocation)
        let headers = views(GroupHeaderRowView.self, in: top).filter { !$0.isHiddenOrHasHiddenAncestor }
        var drawn: NSBitmapImageRep?
        if picture { drawn = try Self.picture(of: h.window) }
        for header in headers {
            let (view, glyph) = try chevron(header)
            let open = header.debugDisclosure?.icon == "disclosure.expanded"
            let want: Facing = open ? .down : .right
            let state = "\(when): \(header.key), \(open ? "open" : "closed")"
            #expect(view.isOpen == open, "\(state): its chevron was told \(view.isOpen ? "open" : "closed")", sourceLocation: sourceLocation)
            let nose = try heading(glyph, in: h.window)
            let shown = facing(nose)
            let layers = describe(chain(glyph))
            print("GROUP-CHEVRON \(state): on screen \(shown.map(\.rawValue) ?? "none"), turned \(rotation(glyph)) rad, layers \(layers)")
            #expect(shown == want, """
                \(state): the arrow points \(shown.map(\.rawValue) ?? "nowhere straight") on screen (heading \(nose.dx), \
                \(nose.dy); glyph turned \(rotation(glyph)) rad), not \(want.rawValue). Layers: \(layers)
                """, sourceLocation: sourceLocation)
            guard let drawn else { continue }
            let ink = try inkFacing(drawn, of: view, in: h.window)
            print("GROUP-CHEVRON \(state): picture \(ink.map(\.rawValue) ?? "no ink")")
            #expect(ink == want, """
                \(state): in the window's picture the arrow's ink points \(ink.map(\.rawValue) ?? "nowhere (no ink found)"), \
                not \(want.rawValue) (chevron shown: \(header.debugDisclosure?.shown ?? false), alpha \(view.alphaValue))
                """, sourceLocation: sourceLocation)
        }
        return headers
    }

    /// Every turn running in the window, read on screen (`expectQuarter`). Returns how many run.
    @discardableResult
    static func expectTurnsStayInTheQuarter(_ h: Harness, _ when: String,
                                            sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
        let top = try #require(h.window.contentView, "the window has no content view", sourceLocation: sourceLocation)
        var running = 0
        for header in views(GroupHeaderRowView.self, in: top) where !header.isHiddenOrHasHiddenAncestor {
            let (_, glyph) = try chevron(header)
            guard let turn = glyph.animation(forKey: DisclosureChevronView.rotation) as? CASpringAnimation else { continue }
            running += 1
            try expectQuarter(glyph, turn, "\(when): \(header.key)", in: h.window, sourceLocation: sourceLocation)
        }
        print("GROUP-CHEVRON \(when): \(running) turns running")
        return running
    }

    /// `turn` sweeps only the quarter between right and down on screen: every angle between its start and its end
    /// heads right, down or between (never up, never left), and so does the glyph as it shows now; its spring cannot
    /// pass its end (at least critically damped, started at rest); and it ends at the angle the glyph rests at.
    static func expectQuarter(_ glyph: CALayer, _ turn: CASpringAnimation, _ what: String, in window: NSWindow,
                              sourceLocation: SourceLocation = #_sourceLocation) throws {
        let from = try #require(radians(turn.fromValue), "\(what): the turn has no start", sourceLocation: sourceLocation)
        let to = try #require(radians(turn.toValue), "\(what): the turn has no end", sourceLocation: sourceLocation)
        var angles = (0...8).map { from + (to - from) * CGFloat($0) / 8 }
        if let showing = glyph.presentation() { angles.append(rotation(showing)) }
        for angle in angles {
            let nose = try heading(glyph, turn: angle, in: window)
            #expect(nose.dx > -0.02 && nose.dy > -0.02, """
                \(what): turned \(angle) rad the arrow heads (\(nose.dx), \(nose.dy)) on screen, outside the quarter \
                between right and down (the turn runs from \(from) to \(to) rad)
                """, sourceLocation: sourceLocation)
        }
        let critical = 2 * (turn.stiffness * turn.mass).squareRoot()
        #expect(turn.damping >= critical * 0.999 && turn.initialVelocity == 0,
                "\(what): the turn's spring (damping \(turn.damping), critical \(critical), velocity \(turn.initialVelocity)) can pass its end",
                sourceLocation: sourceLocation)
        #expect(abs(rotation(glyph) - to) < 0.001, "\(what): the turn ends at \(to) rad but the glyph rests at \(rotation(glyph)) rad",
                sourceLocation: sourceLocation)
    }

    /// Presses group `id`'s header and lifts it, as a drag past the threshold does. Returns the press point.
    static func lift(_ h: Harness, _ id: GroupID) throws -> NSPoint {
        let row = try #require(h.list.displayed.row(for: .group(id)), "the list shows no header of \(id)")
        let point = NSPoint(x: 80, y: row.y + row.height / 2)
        let press = SidebarPress(key: row.key, point: point)
        h.list.press = press
        h.list.beginDrag(press)
        try #require(h.list.drag != nil, "the group did not lift")
        return point
    }

    /// A sidebar that is new: its rows made in the window, and its rows made, configured and laid out before any
    /// window held them and then installed.
    @Test(arguments: [false, true])
    func aNewSidebarShowsEveryGroupArrowRightOrDown(_ builtBeforeItsWindow: Bool) throws {
        let h = try builtBeforeItsWindow ? Self.make(beforeItsWindow: { _ in }) : Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let headers = try Self.expectRightOrDown(h, "first frame")
        #expect(headers.count == 3, "the sidebar draws \(headers.count) group headers, not its three")
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "second frame")
    }

    /// The same sidebar read from the picture AppKit draws of the window, light and dark.
    @Test(arguments: [false, true])
    func thePictureOfTheWindowShowsEveryGroupArrowRightOrDown(_ dark: Bool) throws {
        let h = try Self.make()
        defer { h.window.close() }
        h.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        Self.runFrame(h.window)
        let headers = try Self.expectRightOrDown(h, dark ? "dark" : "light", picture: true)
        #expect(headers.count == 3, "the sidebar draws \(headers.count) group headers, not its three")
    }

    /// The case seen on screen: a group held in a drag. The card carries a second header view for the lifted group,
    /// made and configured with no window and then added to the card. Open and closed, held, moved, and let go.
    @Test(arguments: [false, true])
    func aLiftedGroupsCardShowsItsArrowRightOrDown(_ collapsed: Bool) throws {
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let start = try Self.lift(h, collapsed ? Self.shut : Self.first)
        Self.runFrame(h.window)
        let card = try #require(h.list.drag?.lift, "the drag holds no card")
        let lifted = try Self.expectRightOrDown(h, "held", in: card)
        #expect(lifted.count == 1, "the card draws \(lifted.count) group headers, not the lifted group's one")
        h.list.updateDrag(windowPoint: h.list.convert(NSPoint(x: start.x, y: start.y + 90), to: nil))
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "moved", in: card)
        try Self.expectRightOrDown(h, "moved, every header in the window")
        h.list.cancelDrag()
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "let go")
    }

    /// The lifted card of an open group in the picture AppKit draws of the window, light and dark.
    @Test(arguments: [false, true])
    func thePictureOfALiftedOpenGroupShowsItsArrowDown(_ dark: Bool) throws {
        let h = try Self.make()
        defer { h.window.close() }
        h.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        Self.runFrame(h.window)
        _ = try Self.lift(h, Self.first)
        Self.runFrame(h.window)
        let card = try #require(h.list.drag?.lift, "the drag holds no card")
        let lifted = try Self.expectRightOrDown(h, dark ? "dark, held" : "light, held", in: card, picture: true)
        #expect(lifted.count == 1, "the card draws \(lifted.count) group headers, not the lifted group's one")
        h.list.cancelDrag()
    }

    /// Header views the pool hands to other groups: four structural changes, each listing three groups the sidebar
    /// has not shown, folded the other way round each time, so a view that showed an open group shows a closed one.
    @Test func aHeaderViewShownForAnotherGroupShowsThatGroupsArrow() throws {
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        var seen = try Set(Self.expectRightOrDown(h, "the first groups").map { ObjectIdentifier($0) })
        var reused = 0
        for round in 1...4 {
            let groups = (0..<3).map { Self.group(GroupID("dir-round\(round)-\($0)"), collapsed: ($0 + round).isMultiple(of: 2)) }
            h.model.sections = Self.sections(groups + Self.loose(4))
            h.sidebar.renderNow()
            Self.runFrame(h.window)
            let headers = try Self.expectRightOrDown(h, "round \(round)")
            #expect(headers.count == 3, "round \(round): the sidebar draws \(headers.count) group headers, not its three")
            reused += headers.filter { seen.contains(ObjectIdentifier($0)) }.count
            seen.formUnion(headers.map { ObjectIdentifier($0) })
        }
        print("GROUP-CHEVRON other groups: \(reused) of 12 headers drew in a view that had shown another group")
    }

    /// Headers that scroll out of the rows the list draws and back: their views park and are taken again.
    @Test func headersScrolledAwayAndBackShowTheirArrowsRightOrDown() throws {
        let tail = [Self.group(GroupID("dir-tail-open"), collapsed: false), Self.group(GroupID("dir-tail-shut"), collapsed: true)]
        let h = try Self.make(Self.nodes() + Self.loose(120, "dir-far") + tail)
        defer { h.window.close() }
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "at the top")
        let clip = try #require(h.list.enclosingScrollView?.contentView, "the list is in no scroll view")
        let bottom = max(0, clip.documentRect.maxY - clip.bounds.height)
        for (step, y) in [bottom, 0, bottom / 2, bottom, 0].enumerated() {
            clip.scroll(to: NSPoint(x: 0, y: y))
            h.list.enclosingScrollView?.reflectScrolledClipView(clip)
            h.list.realizeVisibleRows()
            Self.runFrame(h.window)
            let headers = try Self.expectRightOrDown(h, "scroll \(step + 1), to y \(Int(y))")
            if y == bottom || y == 0 { #expect(headers.count >= 2, "scroll \(step + 1): \(headers.count) group headers draw at y \(Int(y))") }
        }
    }

    /// A user's fold and unfold of a group (the header click's path), with the sidebar's springs, under Reduce Motion
    /// and with the sidebar's animations off: at rest after each, and while a turn runs.
    @Test(arguments: ["springs", "reduce motion", "sidebar animations off"])
    func aUsersFoldAndUnfoldLeaveEveryArrowRightOrDown(_ motion: String) throws {
        let design = DesignSettings.shared
        let categories = design.disabledAnimationCategories
        Motion.reduceMotionOverride = motion == "reduce motion"
        if motion == "sidebar animations off" { design.disabledAnimationCategories.insert(.sidebar) }
        defer {
            Motion.reduceMotionOverride = nil
            design.disabledAnimationCategories = categories
        }
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let folds: [(group: GroupID, collapsed: Bool)] = [(Self.shut, false), (Self.first, true), (Self.shut, true), (Self.first, false)]
        for (step, fold) in folds.enumerated() {
            let what = "\(motion), fold \(step + 1) (\(fold.group) \(fold.collapsed ? "closed" : "opened"))"
            h.model.noteUserIntent()
            #expect(h.model.setGroupCollapsed(fold.group, fold.collapsed), "\(what): the model lists no such group")
            let turns = try Self.expectTurnsStayInTheQuarter(h, "\(what), as it starts")
            if motion != "springs" { #expect(turns == 0, "\(what): \(turns) arrows turn on a spring") }
            Self.runFrame(h.window)
            try Self.expectTurnsStayInTheQuarter(h, "\(what), a frame later")
            try Self.expectRightOrDown(h, what)
            let header = try #require(h.list.rowViews[.group(fold.group)] as? GroupHeaderRowView, "\(what): its header left the list")
            #expect(header.debugDisclosure?.icon == (fold.collapsed ? "disclosure.collapsed" : "disclosure.expanded"),
                    "\(what): its header reads \(String(describing: header.debugDisclosure))")
        }
    }

    /// A chevron in the window told to close and open on the sidebar's springs: two whole turns, then open-close-open
    /// with each turn cut short by the next. Every turn stays in the quarter and ends right or down.
    @Test func everyTurnSweepsOnlyTheQuarterBetweenRightAndDown() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let header = try #require(h.list.rowViews[.group(Self.first)] as? GroupHeaderRowView, "the list shows no header of the first group")
        let (view, glyph) = try Self.chevron(header)
        for (step, open) in [false, true, false, true, false, true].enumerated() {
            let what = "turn \(step + 1), to \(open ? "open" : "closed")"
            view.setOpen(open, animated: true)
            let turn = try #require(glyph.animation(forKey: DisclosureChevronView.rotation) as? CASpringAnimation,
                                    "\(what): the chevron took its angle at once, with no turn")
            try Self.expectQuarter(glyph, turn, what, in: h.window)
            // The first two turns end before the next starts (Core Animation removes a turn that ended); the others
            // are still running when the next one starts.
            if step < 2 { glyph.removeAnimation(forKey: DisclosureChevronView.rotation) }
            CATransaction.flush()
            let rest = try Self.facing(Self.heading(glyph, in: h.window))
            #expect(rest == (open ? .down : .right), "\(what): at rest the arrow points \(rest.map(\.rawValue) ?? "nowhere straight") on screen")
        }
    }

    /// A turn that starts while no window holds the sidebar (a user opens one group and closes another in a sidebar
    /// built ahead of its window), then the window takes it: the turn still ends right or down in the window.
    @Test func aTurnStartedBeforeTheWindowEndsRightOrDownInIt() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let h = try Self.make { sidebar in
            sidebar.list.model.noteUserIntent()
            #expect(sidebar.list.model.setGroupCollapsed(Self.shut, false), "the model lists no closed group to open")
            #expect(sidebar.list.model.setGroupCollapsed(Self.first, true), "the model lists no open group to close")
        }
        defer { h.window.close() }
        Self.runFrame(h.window)
        try Self.expectTurnsStayInTheQuarter(h, "in the window, the turns that started before it")
        try Self.expectRightOrDown(h, "in the window, after turns that started before it")
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "a frame later")
    }

    /// A launch: a header is made and told its group is open before any window holds its view, then the window takes
    /// it and lays it out. It rests down there; the user's fold of it turns it from down to right through the quarter
    /// between them, and the user's opening of it again ends down. Seen in a built app before the fix: after one
    /// launch two open groups' arrows rested up in the list, and a click turned one from up to right through the
    /// quarter above.
    @Test func aHeaderToldOpenBeforeItsWindowRestsDownAndItsFoldTurnsInTheQuarter() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        var early: GroupHeaderRowView?
        let h = try Self.make(beforeItsWindow: { sidebar in
            early = sidebar.list.rowViews[.group(Self.first)] as? GroupHeaderRowView
        })
        defer { h.window.close() }
        Self.runFrame(h.window)
        let header = try #require(h.list.rowViews[.group(Self.first)] as? GroupHeaderRowView, "the list shows no header of the first group")
        // What the run exercised, for the reader of its log: whether the header's view was made before the window.
        print("GROUP-CHEVRON launch: header made before its window \(early != nil), the same view in the window \(early === header)")
        #expect(header.debugDisclosure?.icon == "disclosure.expanded", "the first group's header reads \(String(describing: header.debugDisclosure))")
        try Self.expectRightOrDown(h, "launch, first frame in the window")
        let glyph = try Self.chevron(header).glyph
        let down = Self.rotation(glyph)
        h.model.noteUserIntent()
        #expect(h.model.setGroupCollapsed(Self.first, true), "the model lists no first group to fold")
        if let turn = glyph.animation(forKey: DisclosureChevronView.rotation) as? CASpringAnimation {
            let from = try #require(Self.radians(turn.fromValue), "the fold's turn has no start")
            #expect(abs(from - down) < 0.001, "the fold's turn starts at \(from) rad, not where the arrow rested (\(down) rad)")
        }
        let folding = try Self.expectTurnsStayInTheQuarter(h, "launch, the user's fold as it starts")
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "launch, folded by the user")
        h.model.noteUserIntent()
        #expect(h.model.setGroupCollapsed(Self.first, false), "the model lists no first group to open")
        let opening = try Self.expectTurnsStayInTheQuarter(h, "launch, the user's opening as it starts")
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "launch, opened again by the user")
        print("GROUP-CHEVRON launch: \(folding) turns ran for the fold, \(opening) for the opening")
    }

    /// The sidebar leaves its window, its groups change while it is out (a user's fold, then another list of groups),
    /// and it comes back.
    @Test func aSidebarThatLeavesItsWindowAndComesBackShowsEveryArrowRightOrDown() throws {
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "before it leaves")
        let whole = NSRect(origin: .zero, size: Self.size)
        for trip in 1...2 {
            h.window.contentView = NSView(frame: whole)
            Self.runFrame(h.window)
            if trip == 1 {
                h.model.noteUserIntent()
                #expect(h.model.setGroupCollapsed(Self.shut, false), "the model lists no closed group to open")
                #expect(h.model.setGroupCollapsed(Self.first, true), "the model lists no open group to close")
            } else {
                h.model.sections = Self.sections([Self.group(GroupID("dir-back-0"), collapsed: false),
                                                  Self.group(GroupID("dir-back-1"), collapsed: true),
                                                  Self.group(Self.last, collapsed: true)] + Self.loose(4))
            }
            h.sidebar.renderNow()
            h.sidebar.layoutSubtreeIfNeeded()
            h.window.contentView = h.sidebar
            h.sidebar.frame = whole
            Self.runFrame(h.window)
            let headers = try Self.expectRightOrDown(h, "trip \(trip): back in its window")
            #expect(headers.count == 3, "trip \(trip): the sidebar draws \(headers.count) group headers, not its three")
            Self.runFrame(h.window)
            try Self.expectRightOrDown(h, "trip \(trip): a frame later")
        }
    }

    /// Every group folded and unfolded together: by the user in one turn, folded and unfolded again before any frame,
    /// and by a change nobody here asked for (another list of the same groups, which shows with no motion).
    @Test func foldingAndUnfoldingEveryGroupLeavesEveryArrowRightOrDown() throws {
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let all = [Self.first, Self.shut, Self.last]
        for (step, collapsed) in [true, false].enumerated() {
            h.model.noteUserIntent()
            for id in all { h.model.setGroupCollapsed(id, collapsed) }
            try Self.expectTurnsStayInTheQuarter(h, "every group \(collapsed ? "folded" : "unfolded") by the user, as it starts")
            Self.runFrame(h.window)
            let headers = try Self.expectRightOrDown(h, "step \(step + 1): every group \(collapsed ? "folded" : "unfolded") by the user")
            #expect(headers.count == 3 && headers.allSatisfy { ($0.debugDisclosure?.icon == "disclosure.collapsed") == collapsed },
                    "step \(step + 1): \(headers.map { $0.debugDisclosure?.icon ?? "-" }) is not three \(collapsed ? "closed" : "open") headers")
        }
        h.model.noteUserIntent()
        for id in all { h.model.setGroupCollapsed(id, true) }
        for id in all { h.model.setGroupCollapsed(id, false) }
        try Self.expectTurnsStayInTheQuarter(h, "folded and unfolded before any frame, as it starts")
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "folded and unfolded before any frame")
        for collapsed in [true, false] {
            h.model.sections = Self.sections(all.map { Self.group($0, collapsed: collapsed) } + Self.loose(4))
            h.sidebar.renderNow()
            Self.runFrame(h.window)
            let headers = try Self.expectRightOrDown(h, "every group \(collapsed ? "folded" : "unfolded") by a change nobody here asked for")
            #expect(headers.count == 3 && headers.allSatisfy { ($0.debugDisclosure?.icon == "disclosure.collapsed") == collapsed },
                    "\(headers.map { $0.debugDisclosure?.icon ?? "-" }) is not three \(collapsed ? "closed" : "open") headers")
        }
    }

    /// What AppKit tells a view when its window's backing scale changes (the window moved to a display of another
    /// scale): the chevron draws its image again. A test cannot change a real display's scale, so the call is made.
    @Test func aChangeOfBackingScaleKeepsEveryArrowRightOrDown() throws {
        let h = try Self.make()
        defer { h.window.close() }
        Self.runFrame(h.window)
        let headers = try Self.expectRightOrDown(h, "before")
        for header in headers { try Self.chevron(header).view.viewDidChangeBackingProperties() }
        Self.runFrame(h.window)
        try Self.expectRightOrDown(h, "after the backing scale changed")
    }

    /// The sidebar's other disclosure arrows turn nothing: each shows one of two fixed images in an AppKit image view
    /// or button (a section's and a status header's `SidebarStyle.chevron`, a hover card's disclosure). The ink of
    /// each image points right (closed) or down (open).
    @Test func theOtherSidebarArrowsShowAnImageThatPointsRightOrDown() throws {
        for collapsed in [true, false] {
            let picture = try Self.picture(of: SidebarStyle.chevron(collapsed: collapsed))
            let facing = Self.inkFacing(picture, box: CGRect(x: 0, y: 0, width: picture.pixelsWide, height: picture.pixelsHigh))
            #expect(facing == (collapsed ? .right : .down),
                    "a \(collapsed ? "closed" : "open") header's image points \(facing.map(\.rawValue) ?? "nowhere (no ink)")")
        }
        let disclosure = WorkspaceHoverCardDisclosure()
        for expanded in [false, true, false] {
            disclosure.isExpanded = expanded
            let image = try #require(disclosure.shownChevron, "the hover card's disclosure shows no image")
            let picture = try Self.picture(of: image)
            let facing = Self.inkFacing(picture, box: CGRect(x: 0, y: 0, width: picture.pixelsWide, height: picture.pixelsHigh))
            #expect(facing == (expanded ? .down : .right),
                    "the hover card's \(expanded ? "open" : "closed") disclosure points \(facing.map(\.rawValue) ?? "nowhere (no ink)")")
        }
    }
}

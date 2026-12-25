import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Testing

/// The floating sidebar (`sidebar.floatOnHover`, Lawrence 2026-11-08: "if sidebar is closed, we
/// should have a toggleable mode, that will show a floating version of sidebar if mouse moves to
/// left (make it intuitive) this behavior needs to be toggleable"). With the sidebar hidden, the
/// pointer resting on the window's sidebar edge floats it over the content (no relayout); leaving
/// it closes it after a grace delay unless a menu, drag or edit holds it; Toggle Sidebar shows it
/// where it is; the setting turns it off; Home never floats it.
@Suite(.closesItsWindows, .serialized)
@MainActor struct FloatingSidebarTests {
    // MARK: Model

    @Test func aFloatingHiddenSidebarTakesItsWidthButNotTheContentsPlace() {
        let model = SidebarModel()
        model.width = 260
        model.presentation = .hidden
        #expect(model.displayWidth == 0)
        model.isFloating = true
        #expect(model.displayWidth == 260, "the float is the sidebar at the user's width")
        #expect(model.contentInset == 0, "the content keeps the window edge under the float")
        #expect(model.isHidden, "a float is a hidden sidebar: the toggle and saved state still say hidden")
    }

    @Test func toggleSidebarWhileFloatingShowsItWhereItIs() {
        let model = SidebarModel()
        model.width = 260
        model.presentation = .hidden
        model.isFloating = true
        model.toggle()
        #expect(model.presentation == .shown)
        #expect(!model.isFloating, "shown, the sidebar has its place beside the content")
        #expect(model.displayWidth == 260)
        #expect(model.contentInset == 260)
    }

    @Test func showingTheSidebarFromAnyPathEndsTheFloat() {
        let model = SidebarModel()
        model.presentation = .hidden
        model.isFloating = true
        model.presentation = .shown
        #expect(!model.isFloating)
    }

    @Test func theSettingIsOnByDefault() {
        #expect(SidebarSectionsPreferences.defaults.floatOnHover)
    }

    // MARK: Window

    /// A window root in a titled, full-size-content window, sidebar hidden at 260 pt, motion reduced so slides land
    /// in the turn that starts them.
    private func hiddenRoot(clock: ManualClock = ManualClock()) -> (NSWindow, WindowRootView) {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.width = 260
        model.presentation = .hidden
        let root = WindowRootView(sidebar: SidebarContainerView(model: model), revealClock: clock)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = root
        root.sidebar.restore(width: 260, presentation: .hidden)
        root.sidebarHidden = true
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        return (window, root)
    }

    private func withReducedMotion<T>(_ body: () throws -> T) rethrows -> T {
        let previous = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = previous }
        return try body()
    }

    @Test func floatingCoversTheContentWithoutMovingIt() {
        withReducedMotion {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let content = root.contentHost.frame
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            #expect(root.sidebar.isFloatOverlay)
            #expect(root.contentHost.frame == content, "no relayout: the content stays at the window edge under the card")
            #expect(root.sidebar.frame.width == 260 + SidebarContainerView.floatInset)
            #expect(root.sidebar.paneReach == 0, "a card of its own reaches into no gutter")
            #expect(root.sidebar.handle.isHidden, "the float has no resize edge")
            let index = { (view: NSView) in root.subviews.firstIndex { $0 === view } ?? -1 }
            #expect(index(root.sidebar) > index(root.contentHost), "the card draws above the content")
        }
    }

    @Test func theCardIsInsetAndConcentricWithTheWindow() {
        withReducedMotion {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            let inset = SidebarContainerView.floatInset
            let card = root.sidebar.panel.convert(root.sidebar.panel.bounds, to: root)
            #expect(abs(card.minX - inset) < 0.5, "inset from the window's sidebar edge")
            #expect(abs(card.minY - inset) < 0.5 && abs(root.bounds.maxY - card.maxY - inset) < 0.5, "and from its top and bottom")
            #expect(root.sidebar.panel.layer?.cornerRadius == root.mainPaneCornerRadius, "the main pane's concentric radius")
            #expect(root.sidebar.panel.layer?.masksToBounds == true)
        }
    }

    @Test func theFloatEndingLandsBackAtTheHiddenLayout() {
        withReducedMotion {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            let content = root.contentHost.frame
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            root.sidebar.model.isFloating = false
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            #expect(!root.sidebar.isFloatOverlay)
            #expect(root.sidebar.frame.width == 0)
            #expect(root.contentHost.frame == content)
        }
    }

    @Test func pinningAFloatGivesTheSidebarItsPlace() {
        withReducedMotion {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            root.sidebar.model.toggle()
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()
            #expect(!root.sidebar.isFloatOverlay)
            #expect(root.sidebar.frame.width == 260)
            #expect(root.contentHost.frame.minX >= 260, "the content sits beside the shown sidebar")
        }
    }

    @Test func theEdgeZoneSitsOnTheWindowEdgeBelowTheTopRowOnlyWhileHidden() {
        let (window, root) = hiddenRoot()
        defer { window.close() }
        let zone = root.sidebarFloat.edgeZone.frame
        #expect(zone.minX == 0 && zone.width == FloatingSidebarReveal.edgeWidth)
        #expect(zone.maxY <= root.titlebarRevealRegion.frame.minY + 0.5, "the top row's corner opens the toolbar band instead")
        #expect(zone.height > root.bounds.height / 2)
        root.sidebarHidden = false
        root.sidebar.model.presentation = .shown
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        #expect(root.sidebarFloat.edgeZone.frame == .zero, "a shown sidebar has nothing to float")
    }

    @Test func homeNeverFloatsTheSidebar() {
        let (window, root) = hiddenRoot()
        defer { window.close() }
        root.sidebarFloat.isAllowed = { false }
        #expect(!root.sidebarFloat.reveal.canFloat)
        root.needsLayout = true
        root.layoutSubtreeIfNeeded()
        #expect(root.sidebarFloat.edgeZone.frame == .zero)
    }

    // MARK: Reveal timing

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), "\(what)")
    }

    @Test func restingOnTheEdgeFloatsItAndPassingByDoesNot() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        model.presentation = .hidden
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        // A pass: in and out before the intent delay.
        reveal.setEdgeEngaged(true)
        try await clock.waitForSleeper()
        reveal.setEdgeEngaged(false)
        // Leaving cancelled the open: nothing is asleep on the clock, so no amount of time opens it.
        #expect(clock.sleeperCount == 0, "leaving the edge left its open pending")
        clock.advance(by: FloatingSidebarReveal.openDelay)
        #expect(!model.isFloating, "a pointer passing the edge opens nothing")
        // A rest.
        reveal.setEdgeEngaged(true)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.openDelay)
        try await until("resting on the edge floats the sidebar") { model.isFloating }
    }

    /// Lawrence 2026-11-11 (msg 29542): "when hiding sidebar, and my mouse is near left side of screen, it kinda hides
    /// and reappears". Hiding puts the edge zone under a pointer that is already on the window's edge: its probe reads
    /// "inside" at once, and the open delay floated the sidebar straight back. Only an entry opens it: the zone
    /// appearing under the pointer does not count until the pointer has left it once.
    @Test func hidingUnderAPointerOnTheEdgeDoesNotFloatItBack() async throws {
        let clock = ManualClock()
        let model = SidebarModel() // shown
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        model.presentation = .hidden
        // The zone appears under the still pointer (`HoverRevealProbe.readPointer`), then the window's layout reconciles.
        reveal.setEdgeEngaged(true)
        reveal.reconcile()
        try? await clock.waitForSleeper(within: .milliseconds(300))
        clock.advance(by: FloatingSidebarReveal.openDelay)
        try? await clock.waitForSleeper(within: .milliseconds(100))
        #expect(!model.isFloating, "the sidebar the person just hid floated back under a pointer that never moved in")
        // A real entry after the hide floats it.
        reveal.setEdgeEngaged(false)
        reveal.setEdgeEngaged(true)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.openDelay)
        try await until("an entry after the hide floats it") { model.isFloating }
    }

    /// The hide's slide is not over yet: an edge entry during it opens nothing (it reads as part of the hide, not a
    /// peek), and the pointer still there when the slide lands has not entered either.
    @Test func noFloatWhileTheHideSlideRuns() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        var settling = true
        reveal.isSettling = { settling }
        model.presentation = .hidden
        reveal.reconcile()
        reveal.setEdgeEngaged(true) // moved onto the edge mid-slide
        try? await clock.waitForSleeper(within: .milliseconds(300))
        clock.advance(by: FloatingSidebarReveal.openDelay)
        settling = false
        reveal.reconcile() // the slide's last frame
        try? await clock.waitForSleeper(within: .milliseconds(100))
        clock.advance(by: FloatingSidebarReveal.openDelay)
        #expect(!model.isFloating, "an edge reached during the hide's slide floated the sidebar back")
        reveal.setEdgeEngaged(false)
        reveal.setEdgeEngaged(true)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.openDelay)
        try await until("an entry after the slide floats it") { model.isFloating }
    }

    /// The hide's slide lands with the pointer away from the edge, and nothing reconciles at that moment (no layout
    /// change, no pointer event): the person's first move onto the edge must float the sidebar. Before, the edge armed
    /// only on a reconcile that saw the pointer off it, so this first entry did nothing and a second one was needed
    /// (the edge-reveal capture on the fleet, 2026-11-12).
    @Test func theFirstEntryAfterTheHideSlideFloatsIt() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        var settling = true
        reveal.isSettling = { settling }
        model.presentation = .hidden
        reveal.reconcile() // a layout pass during the slide, the pointer far from the edge
        settling = false // the slide's last frame: no reconcile follows
        reveal.setEdgeEngaged(true)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.openDelay)
        try await until("the first entry after the hide floats the sidebar") { model.isFloating }
    }

    @Test func leavingClosesAfterTheGraceDelayAndReturningKeepsIt() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        model.presentation = .hidden
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        model.isFloating = true
        reveal.setPanelEngaged(true)
        reveal.setPanelEngaged(false)
        try await clock.waitForSleeper()
        reveal.setPanelEngaged(true) // back before the delay ran out
        // Coming back cancelled the close: nothing is asleep on the clock, so no amount of time closes it.
        #expect(clock.sleeperCount == 0, "coming back left its close pending")
        clock.advance(by: FloatingSidebarReveal.closeDelay)
        #expect(model.isFloating, "a short overshoot does not drop it")
        reveal.setPanelEngaged(false)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.closeDelay)
        try await until("leaving closes it after the delay") { !model.isFloating }
    }

    @Test func aMenuDragOrEditHoldsItOpenUntilItEnds() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        model.presentation = .hidden
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        var held = true
        // The close deadline asks the hold when it fires: its count is the signal that the deadline ran.
        var asked = 0
        reveal.holdsOpen = {
            asked += 1
            return held
        }
        model.isFloating = true
        reveal.setPanelEngaged(true)
        reveal.setPanelEngaged(false)
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.closeDelay)
        try await until("the close deadline ran and asked the hold") { asked > 0 }
        #expect(model.isFloating, "held open past the delay")
        held = false
        reveal.reconcile()
        try await clock.waitForSleeper()
        clock.advance(by: FloatingSidebarReveal.closeDelay)
        try await until("the hold's end lets it close") { !model.isFloating }
    }

    @Test func theSettingOffOrHomeNeverFloatsAndClosesAnOpenFloat() async throws {
        let clock = ManualClock()
        let model = SidebarModel()
        model.presentation = .hidden
        let reveal = FloatingSidebarReveal(model: model, clock: clock)
        var enabled = false
        reveal.isEnabled = { enabled }
        reveal.setEdgeEngaged(true)
        #expect(!reveal.canFloat)
        enabled = true
        var allowed = false
        reveal.isAllowed = { allowed }
        reveal.reconcile()
        #expect(!reveal.canFloat, "Home shows: no float")
        allowed = true
        model.isFloating = true
        enabled = false
        reveal.reconcile()
        #expect(!model.isFloating, "turning the setting off closes a float at once")
    }

    @Test func aShownSidebarNeverFloats() {
        let model = SidebarModel()
        let reveal = FloatingSidebarReveal(model: model, clock: ManualClock())
        #expect(!reveal.canFloat)
    }

    @Test func aSidebarOwnedChildPanelHoldsTheFloatTakesClicksAndReconcilesOnClose() async throws {
        @MainActor final class TestChildPanel: NSPanel, FloatingSidebarChildPanel {}

        try await withReducedMotion {
            let clock = ManualClock()
            let (window, root) = hiddenRoot(clock: clock)
            defer { window.close() }
            window.orderFrontRegardless()
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()

            let panel = TestChildPanel(contentRect: NSRect(x: 320, y: 200, width: 240, height: 220),
                                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            defer {
                window.removeChildWindow(panel)
                panel.close()
            }
            #expect(root.sidebarFloat.isHeld, "a visible FloatingSidebarChildPanel holds the float open")

            // Pointer leaves the sidebar card while the child panel is open: close delay fires, hold keeps it open.
            root.sidebarFloat.reveal.setPanelEngaged(true)
            root.sidebarFloat.reveal.setPanelEngaged(false)
            try await clock.waitForSleeper()
            clock.advance(by: FloatingSidebarReveal.closeDelay)
            try await Task.sleep(for: .milliseconds(20))
            #expect(root.sidebar.model.isFloating, "leaving the sidebar onto its child panel keeps the float open")

            // Clicking inside the child panel counts as inside and does not collapse the float.
            let inChild = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 40, y: 40), modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            root.sidebarFloat.saw(inChild)
            #expect(root.sidebar.model.isFloating, "a mouse-down inside a sidebar-owned child panel must not close the float")

            // Closing the child panel reconciles the float so the close delay starts and closes it.
            window.removeChildWindow(panel)
            panel.close()
            try await clock.waitForSleeper()
            clock.advance(by: FloatingSidebarReveal.closeDelay)
            try await until("closing the child panel lets the float close") { !root.sidebar.model.isFloating }
        }
    }

    @Test func aClickOutsideSidebarAndOwnedPanelsStillClosesTheFloat() throws {
        @MainActor final class TestChildPanel: NSPanel, FloatingSidebarChildPanel {}

        try withReducedMotion {
            let (window, root) = hiddenRoot()
            defer { window.close() }
            window.orderFrontRegardless()
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()

            let panel = TestChildPanel(contentRect: NSRect(x: 320, y: 200, width: 240, height: 220),
                                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            window.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)
            defer {
                window.removeChildWindow(panel)
                panel.close()
            }

            let outside = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: root.bounds.maxX - 40, y: root.bounds.midY), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            root.sidebarFloat.saw(outside)
            #expect(!root.sidebar.model.isFloating, "a click on the main window outside the float still closes it")
        }
    }

    @Test func groupEditorHoldsFloatingSidebarOpenUntilClosed() async throws {
        @MainActor final class StubGroupEditorSurface: SidebarGroupEditorSurface {
            let panel: NSPanel
            var onClose: (() -> Void)?
            var isShown = false
            var presentedWindow: NSWindow? { isShown ? panel : nil }
            init(panel: NSPanel) { self.panel = panel }
            func present(_ group: SidebarGroup, items: [[SidebarGroupEditorItem]], anchor: PopupAnchor, parent: NSWindow,
                         themeAnchor: NSView, ordersFront: Bool, events: SidebarGroupEditorEvents) {
                isShown = true
                onClose = events.close
                parent.addChildWindow(panel, ordered: .above)
                panel.orderFront(nil)
            }
            func refresh(_ group: SidebarGroup) {}
            func dismiss() {
                isShown = false
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
                let close = onClose
                onClose = nil
                close?()
            }
            func prepare() {}
        }

        try await withReducedMotion {
            let clock = ManualClock()
            let (window, root) = hiddenRoot(clock: clock)
            defer { window.close() }
            window.orderFrontRegardless()
            let (seeded, groupIDs) = try GroupPaletteDefaultTests.sidebar([.blue])
            let groupID = try #require(groupIDs.first)
            root.sidebar.model.sections = seeded.model.sections
            root.sidebar.sidebarView.list.reload(animated: false)
            root.sidebar.model.isFloating = true
            root.sidebar.apply()
            root.layoutSubtreeIfNeeded()

            let panel = NSPanel(contentRect: NSRect(x: 280, y: 200, width: 240, height: 260),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = StubGroupEditorSurface(panel: panel)
            root.sidebar.groupEditorSurface = surface
            defer {
                root.sidebar.sidebarView.list.groupEditor.hide()
                panel.close()
            }

            root.sidebar.sidebarView.list.groupEditing.open(groupID)
            #expect(root.sidebar.editingGroup == groupID, "group editor must open while the sidebar floats")
            #expect(root.sidebarFloat.isHeld)

            let inEditor = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            root.sidebarFloat.saw(inEditor)
            #expect(root.sidebar.model.isFloating, "clicking inside the group editor must keep the floating sidebar open")

            root.sidebarFloat.reveal.setPanelEngaged(true)
            root.sidebarFloat.reveal.setPanelEngaged(false)
            try await clock.waitForSleeper()
            clock.advance(by: FloatingSidebarReveal.closeDelay)
            try await Task.sleep(for: .milliseconds(20))
            #expect(root.sidebar.model.isFloating, "group editor holds the float open past the close delay")

            root.sidebar.sidebarView.list.groupEditor.hide()
            try await clock.waitForSleeper()
            clock.advance(by: FloatingSidebarReveal.closeDelay)
            try await until("closing the group editor reconciles and closes the float") { !root.sidebar.model.isFloating }
        }
    }
}

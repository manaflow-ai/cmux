import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Rows scrolling under a still pointer ask the window server nothing per tick. AppKit sends the list a mouse moved
/// event as the content passes under the pointer; each one went on to the hover cards, whose hit test asks the window
/// server which window is on top at the pointer (its answer is kept for one frame only, on purpose: no notification
/// says another app's window came forward). 114 samples, 83 blocked in the round trip, of 1,847 while Aziz scrolled
/// 1,450 workspaces (2026-12-07). The hover pill still follows every row; the hover cards hear once, at rest.
@MainActor @Suite(.serialized) struct SidebarScrollStillPointerTests {
    private final class Probe {
        var asks = 0
        var time: CFTimeInterval = 100
    }

    private struct Rig {
        let h: SidebarRowGeometryTests.Harness
        let coordinator: HoverCardCoordinator
        let probe: Probe
        /// The pointer, in the window: over the middle of the list.
        let windowPoint: NSPoint

        func moved() -> NSEvent {
            NSEvent.mouseEvent(with: .mouseMoved, location: windowPoint, modifierFlags: [], timestamp: 0,
                               windowNumber: h.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        }

        /// One scroll tick: the clip moves, a display frame passes, AppKit sends the still pointer's event.
        func tick(to y: CGFloat) {
            let clip = h.sidebar.scrollView.contentView
            clip.scroll(to: NSPoint(x: 0, y: y))
            h.sidebar.scrollView.reflectScrolledClipView(clip)
            probe.time += 1.0 / 60
            h.list.mouseMoved(with: moved())
        }
    }

    private func rig() -> Rig {
        let h = SidebarRowGeometryTests.make(400)
        let probe = Probe()
        let coordinator = HoverCardCoordinator()
        coordinator.appIsActive = { true }
        coordinator.mouseButtonDown = { false }
        coordinator.hoverCardsEnabled = { true }
        coordinator.now = { probe.time }
        let window = h.window
        coordinator.windowNumberAt = { [weak window] _ in
            probe.asks += 1
            return window?.windowNumber
        }
        let windowPoint = NSPoint(x: 130, y: 450)
        let screen = window.convertPoint(toScreen: windowPoint)
        coordinator.pointerLocation = { screen }
        h.sidebar.hoverCards = coordinator
        h.list.scrollHoverSettle = .milliseconds(1)
        return Rig(h: h, coordinator: coordinator, probe: probe, windowPoint: windowPoint)
    }

    @Test func rowsPassingUnderAStillPointerAskTheWindowServerOnceAtRest() async throws {
        let rig = rig()
        defer { rig.coordinator.dismiss(.action); rig.h.window.close() }
        let list = rig.h.list
        list.mouseMoved(with: rig.moved()) // the pointer arrives: its own move
        try #require(rig.probe.asks >= 1, "the pointer's own move never reached the hover cards")
        let arrived = rig.probe.asks
        var passed = Set<SidebarRowKey>()
        var y: CGFloat = 0
        for _ in 0..<60 {
            y += 40
            rig.tick(to: y)
            if let key = list.hoveredKey { passed.insert(key) }
        }
        #expect(passed.count >= 20, "the hover followed only \(passed.count) rows under the still pointer")
        #expect(rig.probe.asks - arrived == 0, "60 scroll ticks under a still pointer asked the window server \(rig.probe.asks - arrived) times")

        // At rest the hover cards hear where the pointer is, once.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while rig.probe.asks == arrived, clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(rig.probe.asks - arrived == 1, "at rest the hover cards asked \(rig.probe.asks - arrived) times")
        let rested = try #require(list.hoveredKey, "no row is hovered at rest")
        if case let .workspace(id) = rested {
            #expect(rig.coordinator.machine.lastHit?.id == WorkspaceHoverCardController.targetID(id), "the hover cards' target is not the row at rest")
        }
    }

    /// The pointer's own move, during a scroll too, reaches the hover cards at once.
    @Test func aPointerMoveReachesTheHoverCardsAtOnce() throws {
        let rig = rig()
        defer { rig.coordinator.dismiss(.action); rig.h.window.close() }
        let list = rig.h.list
        list.mouseMoved(with: rig.moved())
        rig.tick(to: 40)
        let before = rig.probe.asks
        rig.probe.time += 1.0 / 60
        let elsewhere = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 120, y: 300), modifierFlags: [], timestamp: 0,
                                           windowNumber: rig.h.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        list.mouseMoved(with: elsewhere)
        #expect(rig.probe.asks == before + 1, "a pointer move asked \(rig.probe.asks - before) times")
        // Out of the list and back to the same place is a move again.
        list.mouseExited(with: elsewhere)
        rig.probe.time += 1.0 / 60
        list.mouseEntered(with: elsewhere)
        #expect(rig.probe.asks == before + 2, "re-entering at the same place asked \(rig.probe.asks - before - 1) times")
    }
}

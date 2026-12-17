import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// What a pane tells its helper about being shown and covered, so the helper's own windows over the pane (a tooltip, a
/// popover, an alert, a sheet) leave the screen with the pane's tab and never lie over a card or sheet of cmux's.
@MainActor @Suite
struct RemoteLayerPaneVisibilityTests {
    typealias Session = RemoteLayerPaneSessionTests

    /// Where cmux's cards are, as the test says.
    @MainActor final class Cards {
        var rects: [NSRect] = []
    }

    let pane = NSRect(x: 100, y: 100, width: 400, height: 300)

    @Test func aPaneInNoWindowOrHiddenIsNotShown() {
        #expect(RemoteLayerPaneVisibility.state(inWindow: false, hidden: false, pane: pane, blocked: false, cards: []) == .init(shown: false))
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: true, pane: pane, blocked: true, cards: [pane]) == .init(shown: false))
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, blocked: false, cards: []) == .init(shown: true))
    }

    /// cmux's approval card over the pane covers it, beside the pane it does not; a sheet or a dialog that blocks the
    /// window covers every pane in it.
    @Test func aCardOrSheetOfCmuxsCoversThePane() {
        let over = NSRect(x: 380, y: 300, width: 300, height: 160)
        let beside = NSRect(x: 600, y: 300, width: 300, height: 160)
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, blocked: false, cards: [beside, over]).covered)
        #expect(!RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, blocked: false, cards: [beside]).covered)
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, blocked: true, cards: []).covered)
    }

    static func visibilities(_ helper: Session.StandInHelper) -> [RemoteLayerMessage.Visibility] {
        helper.messages.compactMap { if case .visibility(let visibility) = $0 { visibility } else { nil } }
    }

    @Test func theHelperHearsWhenItsTabIsHiddenAndShownAgain() async throws {
        let launcher = Session.StandInLauncher()
        let (session, helper, window) = try await Session.running(launcher)
        // Shown and not covered is what a helper takes a pane for: nothing is sent to say so.
        #expect(Self.visibilities(helper).isEmpty)
        session.view.isHidden = true
        try await Session.until { Self.visibilities(helper).last == .init(shown: false) }
        session.view.isHidden = false
        try await Session.until { Self.visibilities(helper).last == .init(shown: true) }
        #expect(Self.visibilities(helper) == [.init(shown: false), .init(shown: true)])
        window.close()
    }

    @Test func theHelperHearsWhenACardOfCmuxsLiesOverThePane() async throws {
        let launcher = Session.StandInLauncher()
        let (session, helper, window) = try await Session.running(launcher)
        let pane = window.convertToScreen(session.view.convert(session.view.bounds, to: nil))
        // A child window that is no card of cmux's (its overlay host is one, the size of the window) covers nothing.
        let cards = Cards()
        session.view.visibility.cards = { cards.rects }
        NotificationCenter.default.post(name: RemoteLayerPaneVisibility.coverChanged, object: nil)
        try await Task.sleep(for: .milliseconds(50)) // test: a turn of the main run loop, for a report that must not come
        #expect(Self.visibilities(helper).isEmpty)
        cards.rects = [NSRect(x: pane.maxX - 120, y: pane.maxY - 80, width: 300, height: 160)]
        NotificationCenter.default.post(name: RemoteLayerPaneVisibility.coverChanged, object: nil)
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: true) }
        cards.rects = []
        NotificationCenter.default.post(name: RemoteLayerPaneVisibility.coverChanged, object: nil)
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: false) }
        window.close()
    }

    /// A window moves with no view callback: the helper hears where the pane went, so what it has open over the pane
    /// follows.
    @Test func aMovedWindowSendsThePanesNewPlace() async throws {
        let launcher = Session.StandInLauncher()
        let (session, helper, window) = try await Session.running(launcher)
        func geometries() -> [RemoteLayerMessage.Geometry] {
            helper.messages.compactMap { if case .geometry(let geometry) = $0 { geometry } else { nil } }
        }
        let before = geometries().count
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 37, y: window.frame.minY + 21))
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
        try await Session.until { geometries().count > before }
        let moved = try #require(geometries().last)
        #expect(moved.screenX == window.frame.minX)
        #expect(moved.screenY == window.frame.minY)
        #expect(moved.fence == nil)
        _ = session
        window.close()
    }
}

import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// What a pane tells its helper about being shown and covered, so the helper's own windows over the pane (a tooltip, a
/// popover, an alert, a sheet) leave the screen with the pane's tab and never lie over a card or sheet of cmux's; and
/// the pane's place while the helper has such a window up, so it follows cmux's window.
@MainActor @Suite(.serialized)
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

    static func geometries(_ helper: Session.StandInHelper) -> [RemoteLayerMessage.Geometry] {
        helper.messages.compactMap { if case .geometry(let geometry) = $0 { geometry } else { nil } }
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
        let cards = Cards()
        session.view.visibility.cards = { cards.rects }
        // A card beside the pane covers nothing.
        cards.rects = [NSRect(x: pane.maxX + 40, y: pane.minY, width: 300, height: 160)]
        session.view.visibility.report()
        cards.rects = [NSRect(x: pane.maxX - 120, y: pane.maxY - 80, width: 300, height: 160)]
        session.view.visibility.report()
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: true) }
        cards.rects = []
        session.view.visibility.report()
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: false) }
        #expect(Self.visibilities(helper) == [.init(shown: true, covered: true), .init(shown: true, covered: false)])
        window.close()
    }

    /// A window moves with no word to the view. While the helper has a window of its own up, each display refresh
    /// reads the pane's place; with none up, no refresh is read at all.
    @Test func whileTheHelperPresentsAMovedWindowSendsThePanesNewPlace() async throws {
        let launcher = Session.StandInLauncher()
        let (session, helper, window) = try await Session.running(launcher)
        let visibility = session.view.visibility
        #expect(!visibility.presenting)
        #expect(!visibility.refreshed())  // nothing up: the refreshes stop
        #expect(visibility.refreshes == 0)
        let before = Self.geometries(helper).count
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 37, y: window.frame.minY + 21))
        #expect(!visibility.refreshed())
        #expect(Self.geometries(helper).count == before)

        helper.send(.presenting(.init(shown: true)))
        try await Session.until { visibility.presenting }
        try await Session.until { Self.geometries(helper).count > before }  // read as it starts presenting
        let moved = try #require(Self.geometries(helper).last)
        #expect(moved.screenX == window.frame.minX)
        #expect(moved.screenY == window.frame.minY)
        #expect(moved.fence == nil)

        let count = Self.geometries(helper).count
        window.setFrameOrigin(NSPoint(x: window.frame.minX - 11, y: window.frame.minY + 5))
        #expect(visibility.refreshed())  // a refresh: the pane's new place goes, and the refreshes keep coming
        try await Session.until { Self.geometries(helper).count > count }
        #expect(Self.geometries(helper).last?.screenX == window.frame.minX)
        #expect(visibility.refreshed())  // nothing moved: nothing more is sent
        try await Task.sleep(for: .milliseconds(50)) // test: a turn for a message that must not come
        #expect(Self.geometries(helper).count == count + 1)

        helper.send(.presenting(.init(shown: false)))
        try await Session.until { !visibility.presenting }
        #expect(!visibility.refreshed())
        window.close()
    }
}

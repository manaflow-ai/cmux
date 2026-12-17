import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// What a pane tells its helper about being shown and covered, so the helper's own windows over the pane (a tooltip, a
/// popover, an alert, a sheet) leave the screen with the pane's tab and never lie over a card or sheet of cmux's.
@MainActor @Suite
struct RemoteLayerPaneVisibilityTests {
    typealias Session = RemoteLayerPaneSessionTests

    let pane = NSRect(x: 100, y: 100, width: 400, height: 300)

    @Test func aPaneInNoWindowOrHiddenIsNotShown() {
        #expect(RemoteLayerPaneVisibility.state(inWindow: false, hidden: false, pane: pane, sheet: false, children: []) == .init(shown: false))
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: true, pane: pane, sheet: true, children: [pane]) == .init(shown: false))
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, sheet: false, children: []) == .init(shown: true))
    }

    /// cmux's approval card is a child window of cmux's window: over the pane it covers it, beside the pane it does not.
    @Test func aCardOrSheetOfCmuxsCoversThePane() {
        let over = NSRect(x: 380, y: 300, width: 300, height: 160)
        let beside = NSRect(x: 600, y: 300, width: 300, height: 160)
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, sheet: false, children: [beside, over]).covered)
        #expect(!RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, sheet: false, children: [beside]).covered)
        #expect(RemoteLayerPaneVisibility.state(inWindow: true, hidden: false, pane: pane, sheet: true, children: []).covered)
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
        let card = NSPanel(contentRect: NSRect(x: 20, y: 20, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        card.isReleasedWhenClosed = false
        window.addChildWindow(card, ordered: .above)
        card.orderFront(nil)
        guard card.isVisible else {  // no window server: a child window never shows
            window.removeChildWindow(card)
            window.close()
            return
        }
        card.setFrame(window.convertToScreen(NSRect(x: 20, y: 20, width: 200, height: 100)), display: false)
        NotificationCenter.default.post(name: RemoteLayerPaneVisibility.coverChanged, object: nil)
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: true) }
        window.removeChildWindow(card)
        card.orderOut(nil)
        NotificationCenter.default.post(name: RemoteLayerPaneVisibility.coverChanged, object: nil)
        try await Session.until { Self.visibilities(helper).last == .init(shown: true, covered: false) }
        _ = session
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

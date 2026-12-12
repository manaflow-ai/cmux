import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// A panel that hides with the app (the palette, the tab group editor) hides when a person switches
/// away; an app that refuses activation (`CMUX_NEXT_NO_ACTIVATE`, the motion-frames bench) is never
/// active, so there the panel must stay on screen or a frame strip of the palette sees nothing (cmux#67976).
@MainActor
@Suite(.closesItsWindows)
struct ActiveAppKeyPanelHidesWithAppTests {
    @Test(arguments: [false, true])
    func thePanelHidesOnDeactivateOnlyInAnAppThatActivates(noActivate: Bool) {
        let saved = WindowPlacement.noActivate
        WindowPlacement.noActivate = noActivate
        defer { WindowPlacement.noActivate = saved }
        let panel = ActiveAppKeyPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        defer { panel.closeAfterTest() }
        #expect(!panel.hidesOnDeactivate)
        panel.hidesWithApp = true
        #expect(panel.hidesWithApp)
        #expect(panel.hidesOnDeactivate == !noActivate)
        panel.hidesWithApp = false
        #expect(!panel.hidesOnDeactivate)
    }
}

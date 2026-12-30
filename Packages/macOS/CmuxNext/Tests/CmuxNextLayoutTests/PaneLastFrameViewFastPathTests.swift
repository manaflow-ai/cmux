import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import QuartzCore
import Testing

@MainActor
@Suite struct PaneLastFrameViewFastPathTests {
    @Test func reusesStaticNoActionsAndGuardsRepeatUpdateLayer() {
        let token = NSObject()
        let frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        let last = PaneCommitMotionLastFrame(contents: token, gravity: .topLeft, scale: 2, rect: frame)
        let view = PaneLastFrameView(last, frame: frame)

        #expect((view.layer?.contents as AnyObject?) === token)
        #expect(view.layer?.actions?.keys.count == PaneLastFrameView.noActions.count)

        view.updateLayer()
        #expect((view.layer?.contents as AnyObject?) === token)

        // Clearing layer.contents causes updateLayer() to restore the retained picture.
        view.layer?.contents = nil
        view.updateLayer()
        #expect((view.layer?.contents as AnyObject?) === token)
    }
}

import AppKit
@testable import CmuxNextRemoteView
import QuartzCore
import Testing

@MainActor @Suite struct RemotePathBadgeActionsTests {
    @Test func remotePathBadgeDotDisablesImplicitActions() {
        let badge = RemotePathBadgeView(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        let dot = badge.dotLayer
        for key in ["bounds", "position", "cornerRadius", "backgroundColor"] {
            #expect(dot.actions?[key] is NSNull)
            #expect(dot.action(forKey: key) == nil)
        }
    }
}

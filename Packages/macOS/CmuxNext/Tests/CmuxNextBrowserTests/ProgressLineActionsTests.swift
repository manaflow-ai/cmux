import AppKit
@testable import CmuxNextBrowser
import QuartzCore
import Testing

@MainActor @Suite struct ProgressLineActionsTests {
    @Test func progressLineBarDisablesBackgroundColorImplicitActionOnly() {
        let view = ProgressLineView(frame: NSRect(x: 0, y: 0, width: 200, height: 2))
        #expect(view.bar.actions?["backgroundColor"] is NSNull)
        #expect(view.bar.action(forKey: "backgroundColor") == nil)
        #expect(view.bar.actions?["bounds"] == nil)
        #expect(view.bar.actions?["position"] == nil)
        #expect(view.bar.actions?["opacity"] == nil)
    }
}

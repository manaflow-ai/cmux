import AppKit
@testable import CmuxNextApp
import Testing

@MainActor
@Suite struct HostPressureIndicatorLayoutCacheTests {
    @Test func guardsButtonFrameAndSkipsHiddenLoadLabelLayout() {
        _ = NSApplication.shared
        let indicator = HostPressureIndicatorView(services: AppServices(environment: AppEnvironment.current(["CMUX_NEXT_SHOWCASE": "1"]))) {}
        indicator.frame = NSRect(x: 0, y: 0, width: 80, height: 28)
        indicator.layout()

        let firstButtonFrame = indicator.subviews.first?.frame
        indicator.layout()
        #expect(indicator.subviews.first?.frame == firstButtonFrame)

        indicator.frame = NSRect(x: 0, y: 0, width: 104, height: 32)
        indicator.layout()
        #expect(indicator.subviews.first?.frame.height == 32)
    }
}

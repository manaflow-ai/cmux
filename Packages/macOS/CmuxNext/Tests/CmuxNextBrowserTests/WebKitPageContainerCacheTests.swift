import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@MainActor
struct WebKitPageContainerCacheTests {
    @Test func skipsRedundantEmulatedPlacementWhenBoundsAndEmulationUnchanged() {
        let page = NSView(frame: .zero)
        let container = WebKitPageContainer(page: page)
        container.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let emuA = BrowserEmulation(
            width: 390,
            height: 844,
            deviceScaleFactor: 3,
            userAgent: "",
            chromiumCallsJSON: "[]"
        )
        let emuB = BrowserEmulation(
            width: 430,
            height: 932,
            deviceScaleFactor: 3,
            userAgent: "",
            chromiumCallsJSON: "[]"
        )

        container.emulation = emuA
        #expect(container.emulatedPlacementApplyCount == 1)

        container.layout()
        container.layout()
        #expect(container.emulatedPlacementApplyCount == 1)

        container.emulation = emuB
        #expect(container.emulatedPlacementApplyCount == 2)

        container.layout()
        #expect(container.emulatedPlacementApplyCount == 2)

        container.setFrameSize(NSSize(width: 900, height: 600))
        #expect(container.emulatedPlacementApplyCount == 3)
    }
}

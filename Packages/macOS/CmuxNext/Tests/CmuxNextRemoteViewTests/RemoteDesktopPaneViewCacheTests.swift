import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor @Suite struct RemoteDesktopPaneViewCacheTests {
    @Test func cachesLayoutFramesAcrossUnchangedPassesAndInvalidatesOnResizeOrRender() {
        let pane = RemoteDesktopPaneView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        var layoutPasses = 0
        pane.onLayoutFrames = { layoutPasses += 1 }

        pane.layout()
        #expect(layoutPasses == 1)

        // Repeated layout at identical bounds and content state hits the layout cache.
        pane.layout()
        pane.layout()
        #expect(layoutPasses == 1)

        // Setting showsChrome to its current value is a no-op.
        pane.showsChrome = true
        pane.layout()
        #expect(layoutPasses == 1)

        // Resizing invalidates cached layout.
        pane.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        pane.layout()
        #expect(layoutPasses == 2)

        pane.layout()
        #expect(layoutPasses == 2)

        // Rendering new state bumps content generation and invalidates cached layout.
        let state = RemotePaneState(hostName: "mac-studio")
        pane.render(state: state, settings: RemoteDesktopSettings())
        pane.layout()
        #expect(layoutPasses == 3)

        pane.layout()
        #expect(layoutPasses == 3)

        // Toggling showsChrome re-renders and invalidates layout.
        pane.showsChrome = false
        pane.layout()
        #expect(layoutPasses == 4)
    }
}

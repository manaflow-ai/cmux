import CoreGraphics
@testable import CmuxNextRemoteBrowser
import Testing

#if DEBUG
/// Remote browser pane 120 Hz negotiation: viewport captures the screen refresh rate
/// (clamped to 1...120, defaulting to 60), `RbScreen` carries it into `rb.open` / `rb.screen`,
/// and `RemoteBrowserOpenGate` emits a resize step when moving between 60 Hz and 120 Hz displays.
struct RemoteBrowserRefreshRateTests {
    @Test func viewportNormalizesRefreshRateInto1To120Hz() {
        #expect(RemoteBrowserViewport(bounds: CGSize(width: 800, height: 600), backingScale: 2).refreshHz == 60)
        #expect(RemoteBrowserViewport(bounds: CGSize(width: 800, height: 600), backingScale: 2, refreshHz: 120).refreshHz == 120)
        #expect(RemoteBrowserViewport(bounds: CGSize(width: 800, height: 600), backingScale: 2, refreshHz: 240).refreshHz == 120)
        #expect(RemoteBrowserViewport(bounds: CGSize(width: 800, height: 600), backingScale: 2, refreshHz: 0).refreshHz == 60)
        #expect(RemoteBrowserViewport(bounds: CGSize(width: 800, height: 600), backingScale: 2, refreshHz: -1).refreshHz == 60)
    }

    @Test func rbScreenCarriesViewportRefreshRateAndOpenGateRenegotiatesOnScreenMove() {
        var gate = RemoteBrowserOpenGate()
        #expect(gate.streaming() == nil)

        let screen60 = RemoteBrowserViewport(bounds: CGSize(width: 1000, height: 700), backingScale: 2, refreshHz: 60)
        let first = gate.viewport(screen60)
        #expect(first == .open(RbScreen(viewport: screen60)))
        if case let .open(opened) = first {
            #expect(opened.refreshHz == 60)
        }

        // Same geometry and refresh rate is a no-op.
        #expect(gate.viewport(screen60) == nil)

        // Moving the same-size window onto a 120 Hz ProMotion display emits a resize with refreshHz = 120.
        let screen120 = RemoteBrowserViewport(bounds: CGSize(width: 1000, height: 700), backingScale: 2, refreshHz: 120)
        let moved = gate.viewport(screen120)
        #expect(moved == .resize(RbScreen(viewport: screen120)))
        if case let .resize(resized) = moved {
            #expect(resized.refreshHz == 120)
        }
    }
}
#endif

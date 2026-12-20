import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The Metal half as its pane lays out mid-switch: a pass at no size keeps the half's last frame and layout, so it
/// never presents a frame of nothing (verify on 7ca739a: blank frames 268 and 218 ms into chat switches).
@MainActor
@Suite("Metal transcript resize")
struct AgentPaneMetalResizeTests {
    @Test func aPaneAtNoSizeKeepsTheHalfsLastFrame() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        let cover = NSView()
        view.setItems([TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "The atlas grows instead of failing.")])
        let pane = NSRect(x: 0, y: 0, width: 800, height: 600)
        let half = try #require(AgentPaneMetalResize.half(of: pane, current: view.frame))
        #expect(half == NSRect(x: 400, y: 0, width: 400, height: 600))
        AgentPaneMetalResize.move(view, cover: cover, to: half)
        #expect(view.frame == half && cover.frame == half)
        #expect(view.surface.viewport.height == 600)
        // The switch's pass at no size, or no width: nothing moves, the chat stays laid out at its width.
        for empty in [NSRect.zero, NSRect(x: 0, y: 0, width: 0, height: 600), NSRect(x: 0, y: 0, width: 800, height: 4)] {
            #expect(AgentPaneMetalResize.half(of: empty, current: view.frame) == nil)
        }
        #expect(view.frame == half && view.surface.viewport.height == 600)
        // The same frame again is no move; a new real size is.
        #expect(AgentPaneMetalResize.half(of: pane, current: view.frame) == nil)
        #expect(AgentPaneMetalResize.half(of: NSRect(x: 0, y: 0, width: 700, height: 600), current: view.frame)
            == NSRect(x: 350, y: 0, width: 350, height: 600))
    }
}
#endif

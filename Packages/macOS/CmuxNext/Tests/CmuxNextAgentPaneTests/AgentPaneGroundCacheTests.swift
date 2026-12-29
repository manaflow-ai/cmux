import AppKit
@testable import CmuxNextAgentPane
import CmuxNextDesign
import Testing

@Suite("AgentPaneGround cache")
@MainActor
struct AgentPaneGroundCacheTests {
    @Test func skipsDuplicatePaintAndPlacementAndUpdatesOnChange() {
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let ground = AgentPaneGround(frame: .zero)
        ground.install(in: pane)

        var paints = 0
        var placements = 0
        ground.onPaint = { paints += 1 }
        ground.onPlace = { placements += 1 }

        let light = ThemeRGB(hex: 0xF7F7F7)
        let dark = ThemeRGB(hex: 0x151518)
        ground.paint(light)
        ground.paint(light)
        #expect(paints == 1)

        ground.paint(dark)
        #expect(paints == 2)

        let content = NSRect(x: 0, y: 0, width: 600, height: 400)
        ground.place(in: content, of: pane)
        ground.place(in: content, of: pane)
        #expect(placements == 1)

        ground.place(in: NSRect(x: 0, y: 0, width: 640, height: 400), of: pane)
        #expect(placements == 2)
    }
}

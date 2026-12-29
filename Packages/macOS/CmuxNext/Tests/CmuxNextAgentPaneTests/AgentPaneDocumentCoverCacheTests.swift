import AppKit
@testable import CmuxNextAgentPane
import Testing

@Suite("AgentPaneDocumentCover cache")
@MainActor
struct AgentPaneDocumentCoverCacheTests {
    @Test func skipsIdenticalLayoutAndThemeApplyAndResetsAcrossCovers() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let cover = AgentPaneDocumentCover()
        host.addSubview(cover.view)
        cover.began(.reload, picture: false, afterCommit: false)

        var layouts = 0
        var themes = 0
        cover.onLayoutFrame = { layouts += 1 }
        cover.onApplyTheme = { themes += 1 }

        let rect = NSRect(x: 0, y: 0, width: 400, height: 300)
        cover.layOut(rect, in: host)
        cover.layOut(rect, in: host)
        #expect(layouts == 1)

        cover.layOut(NSRect(x: 0, y: 0, width: 480, height: 300), in: host)
        #expect(layouts == 2)

        cover.applyTheme(color: NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1), appearance: .aqua, in: host)
        cover.applyTheme(color: NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1), appearance: .aqua, in: host)
        #expect(themes == 1)

        cover.applyTheme(color: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1), appearance: .darkAqua, in: host)
        #expect(themes == 2)

        _ = cover.ended(painted: true)
        cover.began(.reload, picture: false, afterCommit: false)
        cover.applyTheme(color: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1), appearance: .darkAqua, in: host)
        #expect(themes == 3)
    }
}

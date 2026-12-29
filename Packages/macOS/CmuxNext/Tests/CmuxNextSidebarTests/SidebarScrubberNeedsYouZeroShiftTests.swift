import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

@MainActor
struct SidebarScrubberNeedsYouZeroShiftTests {
    @Test func nowPlayingScrubberDisablesImplicitBackgroundColorActions() throws {
        let scrubber = SidebarNowPlayingScrubber(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        let track = try #require(scrubber.fill.superlayer)
        for sub in [track, scrubber.fill, scrubber.thumb] {
            #expect(sub.action(forKey: "backgroundColor") is NSNull, "scrubber layer should disable implicit backgroundColor action")
        }
        scrubber.applyColors()
        for sub in [track, scrubber.fill, scrubber.thumb] {
            #expect(sub.animationKeys() ?? [] == [])
        }
    }

    @Test func needsYouTrayAndRowLayersDisableImplicitCoreAnimationActions() throws {
        let tray = SidebarNeedsYouTrayView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        let trayLayers = try #require(tray.layer?.sublayers?.filter { $0.delegate == nil })
        #expect(trayLayers.count == 3)
        for sub in trayLayers {
            for key in ["bounds", "position", "hidden", "backgroundColor", "cornerRadius"] {
                #expect(sub.action(forKey: key) is NSNull, "tray layer should disable implicit action for \(key)")
            }
        }
        let firstRow = try #require(tray.rows.first)
        let glyph = try #require(firstRow.layer?.sublayers?.first(where: { $0.delegate == nil }))
        for key in ["bounds", "position", "hidden", "backgroundColor", "cornerRadius"] {
            #expect(glyph.action(forKey: key) is NSNull, "tray row glyph should disable implicit action for \(key)")
        }
    }
}

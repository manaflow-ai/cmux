import AppKit
@testable import CmuxNextPalette
import QuartzCore
import Testing

@MainActor struct PaletteFooterZeroShiftTests {
    @Test func fillPillRimLayersDisableImplicitActions() throws {
        let footer = PaletteFooterView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        footer.layout()
        let fillPill = try #require(footer.subviews.first { ($0.layer?.sublayers?.count ?? 0) == 2 })
        let rims = try #require(fillPill.layer?.sublayers)
        #expect(rims.count == 2)

        for rim in rims {
            for key in ["bounds", "position", "frame", "cornerRadius", "cornerCurve", "borderColor", "borderWidth", "hidden"] {
                #expect(rim.actions?[key] is NSNull, "PaletteFooterView rim layer must suppress implicit \(key) action")
            }
        }
    }
}

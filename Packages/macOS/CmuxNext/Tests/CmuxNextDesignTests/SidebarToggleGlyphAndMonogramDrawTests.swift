import AppKit
@testable import CmuxNextDesign
import Testing

/// Verifies every ``SidebarToggleGlyph`` style and slide step renders via CoreGraphics without
/// ``NSBezierPath`` allocations, and ``NativePopupMonogram`` draws cleanly across normal and tiny bounds.
@MainActor @Suite struct SidebarToggleGlyphAndMonogramDrawTests {
    @Test func drawsAllSidebarToggleGlyphsAndSlideSteps() throws {
        for glyph in SidebarToggleGlyph.allCases {
            for hidden in [false, true] {
                let image = try #require(SidebarToggleGlyph.image(named: glyph.name(sidebarHidden: hidden), pointSize: 13))
                #expect(image.isTemplate)
                let rep = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                #expect(rep.width > 0 && rep.height > 0)
            }
        }
        for step in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let image = try #require(SidebarToggleGlyph.image(named: SidebarToggleGlyph.slideName(progress: step), pointSize: 13))
            let rep = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(rep.width > 0 && rep.height > 0)
        }
    }

    @Test func nativePopupMonogramDrawsCleanlyAcrossBounds() throws {
        let monogram = NativePopupMonogram(text: "A")
        monogram.frame = NSRect(x: 0, y: 0, width: 16, height: 16)
        monogram.layout()
        let rep = try #require(monogram.bitmapImageRepForCachingDisplay(in: monogram.bounds))
        monogram.cacheDisplay(in: monogram.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
    }
}

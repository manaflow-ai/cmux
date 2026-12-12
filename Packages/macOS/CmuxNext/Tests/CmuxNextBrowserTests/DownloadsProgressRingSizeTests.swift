import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Lawrence 2026-12-08: "download button needs to be consistently sized (i'm in compact mode)". The Downloads
/// button's progress ring took the hover box less 2.5 pt, so at Compact it nearly filled the box, about twice the ink
/// of the glyphs beside it. The test draws the real toolbar button at every density: the ring is the idle Downloads
/// glyph's ink, well inside the hover box, and the arrow inside it draws smaller; with no download it is the glyph again.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct DownloadsProgressRingSizeTests {
    @Test(arguments: DensityPreset.allCases)
    func theRingKeepsTheGlyphsSize(density: DensityPreset) {
        let before = DesignSettings.shared.densityTokens
        defer { DesignSettings.shared.densityTokens = before }
        DesignSettings.shared.densityTokens = density.tokens
        let box = OmnibarStyle.toolbarIconSize
        let side = OmnibarStyle.buttonSize
        let button = ChromeIconButton(icon: .browserToolbarDownloadsActive, label: "Downloads", action: nil, target: nil, toolbar: true)
        button.frame = NSRect(x: 0, y: 0, width: side, height: side)
        button.progress = 0.5
        button.layoutSubtreeIfNeeded()

        let ring = button.progressRing
        #expect(ring.isShown, "\(density): no ring while a download runs")
        #expect(box * ToolbarProgressRing.glyphRatio >= 12, "\(density): the arrow (\(box * ToolbarProgressRing.glyphRatio) pt) is under the icon floor")
        #expect(abs(ring.outerSide - box * ToolbarProgressRing.outerRatio) < 0.01,
                "\(density): the ring is \(ring.outerSide) pt, the idle glyph's ink \(box * ToolbarProgressRing.outerRatio) pt")
        #expect(ring.outerSide <= side - 4, "\(density): the ring (\(ring.outerSide) pt) fills the \(side) pt button")
        let arrow = button.drawnGlyph?.size.width ?? 0
        #expect(abs(arrow - box * ToolbarProgressRing.glyphRatio) < 0.01, "\(density): the arrow in the ring is \(arrow) pt")

        button.progress = nil
        button.layoutSubtreeIfNeeded()
        #expect(!ring.isShown, "\(density): the ring stays after the download")
        #expect(abs((button.drawnGlyph?.size.width ?? 0) - box) < 0.01, "\(density): the glyph did not get its size back")
    }
}

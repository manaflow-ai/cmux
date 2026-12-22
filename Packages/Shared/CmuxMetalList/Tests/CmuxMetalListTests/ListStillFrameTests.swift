@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import CoreText
import Foundation
import Testing

/// A row at work: its text, and CmuxSpinner's dots, which move on their own every frame.
final class WorkingRowPresenter: ListRowPresenter {
    let font = CTFontCreateUIFontForLanguage(.system, 13, nil)!

    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        builder.rect(CGRect(x: 4, y: 4, width: 232, height: 36), fill: ListColor(hex: 0xE5E5EA), radius: 6)
        let line = builder.line("An agent at work in \(row.id)", font: font, maxWidth: 180)
        builder.text(line, at: CGPoint(x: 28, y: 27), color: ListColor(hex: 0x1C1C1E))
        builder.dots(in: CGRect(x: 8, y: 16, width: 12, height: 12), color: ListColor(hex: 0x0A84FF))
        return 44
    }
}

/// A visible working row redraws the list every frame for its dots. A frame where nothing but time moved keeps
/// the other quads and makes the dots' alone, and draws what a whole build draws (the iPhone list's open: about 1 ms
/// of main thread a frame making every glyph's quad again, 2026-12-22).
@Suite struct ListStillFrameTests {
    @MainActor private func surface() throws -> ListSurface {
        let surface = try #require(ListSurface(presenter: WorkingRowPresenter(), motion: .none, scale: 3))
        surface.engine.backgroundLayout = false
        // iOS's behaviour (its default there); the Mac builds every frame whole (`keepsStillQuadsWhereTheyCameFrom`).
        surface.renderer.keepsStillQuads = true
        surface.engine.setViewport(width: 240, height: 100, scale: 3)
        let rows = (0..<4).map { ListRow(id: "row\($0)", content: $0) }
        surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: rows)]), animated: false)
        return surface
    }

    /// Each quad's fields as text (no padding bytes compared).
    private static func bytes(_ quads: [ListQuad]) -> [String] {
        quads.map { "\($0)" }
    }

    @MainActor @Test func aFrameWhereOnlyTimeMovedKeepsItsStillQuads() throws {
        let kept = try surface()
        let first = kept.engine.frame(at: 1)
        #expect(first.hasSpinner)
        kept.renderer.build(first, scale: 3)
        let firstQuads = kept.renderer.quads
        let later = kept.engine.frame(at: 1.35)
        kept.renderer.build(later, scale: 3)
        #expect(kept.renderer.framesKeptStill == 1)
        #expect(Self.bytes(kept.renderer.quads) != Self.bytes(firstQuads), "the dots moved")

        let whole = try surface()
        _ = whole.engine.frame(at: 1)
        whole.renderer.build(whole.engine.frame(at: 1.35), scale: 3)
        #expect(whole.renderer.framesKeptStill == 0)
        #expect(whole.renderer.quads.count == kept.renderer.quads.count)
        #expect(Self.bytes(whole.renderer.quads) == Self.bytes(kept.renderer.quads))
    }

    @MainActor @Test func aFrameWhereRowsMovedIsBuiltWhole() throws {
        let kept = try surface()
        kept.renderer.build(kept.engine.frame(at: 1), scale: 3)
        kept.engine.setOffset(20)
        kept.renderer.build(kept.engine.frame(at: 1.1), scale: 3)
        #expect(kept.renderer.framesKeptStill == 0)
        kept.renderer.build(kept.engine.frame(at: 1.2), scale: 3)
        #expect(kept.renderer.framesKeptStill == 1)
    }

    /// Keeping still quads is iOS's (msb-ios-metal): it draws a frame's time-driven items last. The Mac builds every
    /// frame whole, in its items' order, as before the engines merged.
    @MainActor @Test func keepsStillQuadsWhereTheyCameFrom() throws {
        #if os(iOS)
        #expect(ListRenderer.keepsStillQuadsByDefault)
        #else
        #expect(!ListRenderer.keepsStillQuadsByDefault)
        let mac = try surface()
        mac.renderer.keepsStillQuads = false
        mac.renderer.build(mac.engine.frame(at: 1), scale: 3)
        mac.renderer.build(mac.engine.frame(at: 1.35), scale: 3)
        #expect(mac.renderer.framesKeptStill == 0)
        #endif
    }
}

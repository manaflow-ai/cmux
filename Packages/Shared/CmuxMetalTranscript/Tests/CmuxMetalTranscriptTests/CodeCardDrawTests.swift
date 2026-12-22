#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Testing

/// A Mac pane's code card as the renderer draws it (the quads a frame hands the GPU): one card however its lines
/// split into blocks, and a long line cut where React's scroll box cuts it.
@MainActor @Suite("Code card draw")
struct CodeCardDrawTests {
    static let code = """
        A line of prose over a table.

        | step | ms |
        |---|---|
        | token | 1190 |
        | review | 4512 |

        ```python
        struct Atlas { width: u32, height: u32, shelves: Vec<Shelf> }
        const MAX_GLYPHS: usize = 65_536;
        fn layout(blocks: &[Block], width: f32) -> Vec<Line> {
            let mut lines = Vec::with_capacity(blocks.len() * 4);
        }
        ```

        """

    static func view(width: CGFloat, text: String) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 600))
        view.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: Array(text.utf8))])
        return view
    }

    /// The card's ring quads, top to bottom.
    static func rings(_ surface: TranscriptSurface) -> [QuadInstance] {
        let ring = surface.renderer.palette[MacColor.cardRing.index]
        let color = SIMD4<Float>(ring.r, ring.g, ring.b, ring.a)
        return surface.renderer.instances.filter { $0.kind == 2 && $0.color == color }.sorted { $0.origin.y < $1.origin.y }
    }

    /// Every slice of the card meets the next on the same pixel row, at any scroll offset and at 1x and 2x: blocks
    /// start on whole pixels while a slice's height need not be whole (the first line's 45.5 header), and the page
    /// showed through as a 1 px line between a Python card's first and second lines (verify 627660d
    /// 3-code-stray-line, both themes, moving with the content).
    @Test(arguments: [1.0, 2.0])
    func aCodeCardsSlicesMeetAtEveryOffset(scale: Double) throws {
        // Enough prose above that the card scrolls through the viewport's middle.
        let prose = String(repeating: "A line of prose over the card, long enough to wrap in the column once or twice.\n\n", count: 30)
        let view = try Self.view(width: 800, text: prose + Self.code)
        let surface = view.surface, viewport = surface.viewport, document = surface.document
        viewport.scale = scale
        _ = viewport.frame()
        let first = try #require((0..<document.blockCount).first { document.blocks[$0].kind == .codeLine })
        var frames = 0
        for step in -800...160 {
            viewport.setOffset(document.top(of: first) + Double(step) / 8 - 100, byReader: true)
            let visible = viewport.frame().blocks
            surface.renderer.build(visible, document: document, overlay: .init(), scale: Float(scale), width: 800)
            // build() draws each block's rects in order, a code slice's ring first (MacAgentPanePresenter.card).
            var at = 0, rings: [(index: Int, quad: QuadInstance)] = []
            for block in visible {
                if document.blocks[block.index].kind == .codeLine, !block.block.rects.isEmpty {
                    rings.append((block.index, surface.renderer.instances[at]))
                }
                at += block.block.rects.count
            }
            for (above, below) in zip(rings, rings.dropFirst()) where below.index == above.index + 1 {
                frames += 1
                let seam = below.quad.origin.y - (above.quad.origin.y + above.quad.size.y)
                #expect(abs(seam) < 0.001, "offset \(viewport.offset) at \(scale)x: \(seam) px between blocks \(above.index) and \(below.index)")
            }
        }
        #expect(frames > 100, "offset \(viewport.offset) of \(viewport.maxOffset), first code block \(first)")
    }

    /// In a narrow pane an unwrapped line runs to the card's ring and is cut there mid-glyph, on the pixel: React's
    /// body keeps a 1 px right margin and scrolls (verify 627660d r-narrow-code: Metal stopped about 11 px short,
    /// dropping every glyph that started past 12 from the edge).
    @Test(arguments: [1.0, 2.0])
    func aLongCodeLineIsCutAtTheCardsRing(scale: Double) throws {
        // W fills its advance in Menlo, so wherever the cut falls a glyph's ink reaches it (no space or bearing gap).
        let line = String(repeating: "W", count: 100)
        let view = try Self.view(width: 280, text: "```python\n\(line)\n```\n")
        let surface = view.surface
        let visible = surface.viewport.frame().blocks
        surface.renderer.build(visible, document: surface.document, overlay: .init(), scale: Float(scale), width: 280)
        let ring = try #require(Self.rings(surface).first)
        // The cut lands on the pixel at or inside the ring's inner edge.
        let cut = (ring.origin.x + ring.size.x - Float(scale)).rounded(.down)
        // The shader draws a quad only inside its clip.
        let glyphs = surface.renderer.instances.filter { ($0.kind == 0 || $0.kind == 1) && $0.clip.y > 0 }
        let reach = try #require(glyphs.map { min($0.origin.x + $0.size.x, $0.clip.y) }.max())
        #expect(reach <= cut + 0.001, "ink past the ring: \(reach) > \(cut)")
        #expect(reach >= cut - 1.5 * Float(scale), "ink stops \(cut - reach) px short of the ring")
        // Cut, not faded or squeezed, and nothing of the rest of the line is looked up.
        #expect(glyphs.allSatisfy { $0.uv.z == $0.size.x && $0.clip.w == 0 })
        #expect(glyphs.count < 60)
    }
}
#endif

@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import Testing

/// Rows with an opaque cell background, as the phone's rows draw theirs (`WorkspacesMetalPresenter`'s cell fill), and
/// a working row's dots on the first.
final class OpaqueCellPresenter: ListRowPresenter {
    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        builder.rect(CGRect(x: 0, y: 0, width: 200, height: 44), fill: ListColor(hex: 0xFFFFFF))
        if row.id == "r0" { builder.dots(in: CGRect(x: 8, y: 16, width: 12, height: 12), color: ListColor(hex: 0x0A84FF)) }
        return 44
    }
}

/// The host's mark (the phone's drop line) draws over the rows in place, as the UIKit list's line view sits over its
/// cells (zPosition 1000), and under a lifted row. Drawn under the rows, the cells' opaque fill covered the line where
/// it crossed them: the parity run at 2423fa34 showed 4 of its 9 pixel rows at 3x where the UIKit list showed all 9
/// (out-of-group, pinned).
@Suite struct ListHostMarkTests {
    /// 3 pt across the edge between r0 and r1 (y 44), black.
    static let line = ListHighlight(frame: CGRect(x: 20, y: 42.5, width: 160, height: 3), fill: ListColor(hex: 0x000000),
                                    radius: 1.5)

    @MainActor func surface() throws -> ListSurface {
        let surface = try #require(ListSurface(presenter: OpaqueCellPresenter(), motion: .none, scale: 2))
        surface.engine.backgroundLayout = false
        surface.backgroundColor = .white
        surface.engine.setViewport(width: 200, height: 132, scale: 2)
        let rows = (0..<3).map { ListRow(id: "r\($0)", content: $0) }
        surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: rows)]), animated: false)
        return surface
    }

    /// The green channel on the line's 6 pixel rows (85 to 90 at 2x), at the line's middle column.
    static func lineRows(_ image: CGImage) -> [Int] {
        let bytes = pixels(image)
        return (85...90).map { y in Int(bytes[(y * image.width + 200) * 4 + 1]) }
    }

    @MainActor @Test func theMarkDrawsOverTheCellsItCrosses() throws {
        let surface = try surface()
        let bare = try #require(surface.renderImage(surface.engine.frame(at: 1)))
        #expect(Self.lineRows(bare).allSatisfy { $0 > 240 }, "the cells are opaque white")
        surface.engine.contentMark = Self.line
        let marked = try #require(surface.renderImage(surface.engine.frame(at: 2)))
        #expect(Self.lineRows(marked).allSatisfy { $0 < 16 }, "\(Self.lineRows(marked))")
    }

    /// A frame where only the dots moved keeps its quads and makes the dots again: the mark still goes last, over them.
    @MainActor @Test func aStillFrameKeepsTheMarkOverEverything() throws {
        let surface = try surface()
        surface.renderer.keepsStillQuads = true
        surface.engine.contentMark = Self.line
        surface.renderer.build(surface.engine.frame(at: 1), scale: 2)
        #expect(surface.renderer.quads.last?.size == SIMD2<Float>(320, 6))
        surface.renderer.build(surface.engine.frame(at: 1.35), scale: 2)
        #expect(surface.renderer.framesKeptStill == 1)
        #expect(surface.renderer.quads.last?.size == SIMD2<Float>(320, 6))
    }

    /// A row the engine lifts itself (the Mac's drag) passes over the mark, as the system's drag preview does on the
    /// phone.
    @MainActor @Test func aLiftedRowPassesOverTheMark() throws {
        let surface = try surface()
        let delegate = ListDragKeepsSlotsTests.DropsWithoutAnimation()
        surface.engine.dragDelegate = delegate
        delegate.engine = surface.engine
        surface.engine.contentMark = Self.line
        _ = surface.engine.frame(at: 1)
        #expect(surface.engine.beginDrag(rowID: "r2", at: CGPoint(x: 100, y: 110)))
        _ = surface.engine.moveDrag(to: CGPoint(x: 100, y: 64))
        let frame = surface.engine.frame(at: 2)
        #expect(frame.rows.last?.isLifted == true)
        let image = try #require(surface.renderImage(frame))
        #expect(Self.lineRows(image).allSatisfy { $0 > 200 }, "\(Self.lineRows(image))")
    }
}

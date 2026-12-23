#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What a call returned or wrote, as measured in React's page: small at the end of its line, whole under it once that is open, and in a
/// row its page laid out itself. A picture in a file the call named was never drawn, nor were one of an MCP call or a video's frames.
@MainActor @Suite("A call's pictures")
struct CallPictureTests {
    private static func shown(_ id: String, _ width: CGFloat, _ height: CGFloat) -> RichPicture {
        var picture = RichPicture(src: RichPicture.sent(id), alt: "North bed")
        (picture.size, picture.press) = (CGSize(width: width, height: height), "press:pic:\(id)")
        return picture
    }

    private static func item(_ pictures: [RichPicture], open: Bool = false, text: String = "") -> TranscriptItem {
        var item = PageLineTests.line("call", "Looked at the beds", open: open, text: text)
        item.pictures = pictures
        return item
    }

    private static func block(_ item: TranscriptItem, width: CGFloat = 800) throws -> (block: LaidBlock, top: CGFloat, column: MacAgentPanePresenter.Column) {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 900))
        view.setItems([item])
        let block = view.surface.document.laidBlock(0).block, presenter = try #require(view.surface.document.presenter as? MacAgentPanePresenter)
        return (block, try #require(block.icons.first).rect.minY - 8, presenter.column(width))
    }

    private static func press(_ block: LaidBlock) -> [String] { block.controls.map(\.action) }

    @Test func aClosedLineHasOneAtItsEnd() throws {
        let (block, top, column) = try Self.block(Self.item([Self.shown("a", 880, 520), Self.shown("b", 390, 844)])), chip = try #require(block.pictures.first)
        #expect(block.pictures.count == 1 && chip.src == "sent:a" && chip.fills && chip.sized && chip.radius == 8)
        #expect(chip.frame == CGRect(x: column.right - 34, y: top + 4, width: 34, height: 24) && block.height == top + 32)
        #expect(Self.press(block) == ["toggle", "press:pic:a"] && block.controls[0].rect.maxX == column.right - 42)
        #expect(block.controls[1].rect == chip.frame && block.controls[1].label == "North bed")
        // The host has a larger one for the pointer on it, and none for those under an open line.
        #expect(block.anchors == [PlacedAnchor(on: .control(1), rect: chip.frame)])
        #expect(try Self.block(Self.item([Self.shown("a", 880, 520)], open: true)).block.anchors.isEmpty)
    }

    /// The page keeps the room of one that is not there. One it cannot show has a frame, and no press of its own.
    @Test func oneThatDoesNotShowKeepsItsRoom() throws {
        let gone = try Self.block(Self.item([RichPicture(src: "/beds/plan.png", alt: "", state: .gone)])), none = try Self.block(Self.item([]))
        #expect(gone.block.pictures.isEmpty && Self.press(gone.block) == ["toggle"] && gone.block.controls[0].rect.maxX == gone.column.right - 42)
        #expect(none.block.controls[0].rect.maxX == none.column.right && gone.block.icons.count == none.block.icons.count)
        let card = try Self.block(Self.item([RichPicture(src: "/beds/plan.png", alt: "", state: .card)])), frame = try #require(card.block.rects.last)
        #expect(frame.rect == CGRect(x: card.column.right - 34, y: card.top + 4, width: 34, height: 24) && frame.radius == 4)
        #expect(card.block.pictures.isEmpty && Self.press(card.block) == ["toggle"] && card.block.icons.count == none.block.icons.count + 1)
    }

    /// Each has its own size but for 320 across and 360 down, and the next is 8 after it, or 8 under it where the column ends.
    @Test func anOpenLineHasAllOfThem() throws {
        let pictures = [Self.shown("a", 880, 520), Self.shown("b", 390, 844), Self.shown("c", 200, 100)]
        let (block, top, column) = try Self.block(Self.item(pictures, open: true)), frames = block.pictures.map(\.frame), from = top + 32 + 4 + 4
        #expect(frames.count == 3 && frames[0].minX == column.proseLeft && frames[0].minY == from && frames[0].width == 320)
        #expect(abs(frames[0].height - 189.09) < 0.01 && abs(frames[1].minX - frames[0].maxX - 8) < 0.01 && abs(frames[1].width - 166.35) < 0.01 && abs(frames[1].height - 360) < 0.01)
        #expect(abs(frames[2].minX - frames[1].maxX - 8) < 0.01 && frames[2].size == CGSize(width: 200, height: 100))
        #expect(abs(block.height - (from + 360 + 8)) < 0.01 && Self.press(block).filter { $0 != "toggle" } == ["press:pic:a", "press:pic:b", "press:pic:c"])
        #expect(!block.pictures.contains { $0.fills } && block.controls.first { $0.action == "toggle" }?.rect.maxX == column.right)
        let narrow = try Self.block(Self.item(pictures, open: true), width: 480).block.pictures.map(\.frame)
        #expect(narrow[1].minX == narrow[0].minX && abs(narrow[1].minY - narrow[0].maxY - 8) < 0.01)
    }

    /// What it printed is 8 under them, in its card, and so is what comes after a call whose pictures are all gone.
    @Test func whatComesNextIsUnderThem() throws {
        let (block, top, _) = try Self.block(Self.item([Self.shown("a", 200, 100)], open: true, text: "3 beds")), card = try #require(block.rects.first)
        #expect(card.rect.minY == top + 32 + 4 + 4 + 100 + 8 && block.pictures.count == 1)
        let gone = try Self.block(Self.item([RichPicture(src: "/beds/plan.png", alt: "", state: .gone)], open: true))
        #expect(gone.block.height == gone.top + 32 + 4 + 12 && gone.block.pictures.isEmpty)
    }

    /// One whose size is not known has a frame of 16 by 10, with no name made of what it is asked for by.
    @Test func oneOfUnknownSizeWaitsInAFrame() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 900))
        view.setItems([Self.item([RichPicture(src: RichPicture.sent("held:1a2b"), alt: "")], open: true)])
        let waiting = view.surface.document.laidBlock(0).block, frame = try #require(waiting.pictures.first)
        #expect(!frame.sized && frame.frame.size == CGSize(width: 320, height: 200) && !waiting.text.contains("1a2b"))
        view.surface.setPicture(try ReplyPictureTests.picture(40, 20), size: CGSize(width: 160, height: 80), for: RichPicture.sent("held:1a2b"))
        let here = view.surface.document.laidBlock(0).block
        #expect(here.pictures.map(\.sized) == [true] && here.pictures.map(\.frame.size) == [CGSize(width: 160, height: 80)])
        #expect(waiting.glyphs.count == here.glyphs.count)
    }

    /// A video's frame: the page's box under the picture, the picture, and over it the time in a badge. The badge and its words draw with
    /// the picture, in the colours the row has where the pointer is.
    @Test func aPictureInARowThePageLaidOutHasItsBadgeOverIt() throws {
        var ring = RowFace.Piece([24, 4, 112, 63], 1), still = RowFace.Piece([25, 5, 110, 61], 0), badge = RowFace.Piece([28, 48, 30, 15], 2)
        var time = RowFace.Piece([31, 48, 24, 15], 3), name = RowFace.Piece([150, 4, 60, 16], 3)
        (ring.line, ring.round, badge.round, badge.on) = (1, 8, 4, [[0, 4]])
        (still.img, still.fill, still.round) = ("f1", true, 7)
        (time.t, time.px, time.wt, time.on) = ("0:12", 11, 500, [[0, 5]])
        (name.t, name.px, name.wt) = ("beds.mov", 13, 400)
        var item = TranscriptItem(id: "frames", role: .assistant, kind: .tool, string: "")
        item.face = RowFace(w: 740, h: 71, at: [ring, still, badge, time, name], spots: [RowFace.Spot([[24, 4, 112, 63]], press: "b1")])
        let host = try PaneHost(items: [item]), presenter = try #require(host.document.presenter as? MacAgentPanePresenter), surface = host.view.surface
        let paints = [RGBA(0, 0, 0, 0)] + (1...5).map { RGBA(hex: 0x111111 * UInt32($0)) }
        presenter.setPaints(paints)
        host.view.refreshPalette()
        let row = try #require(surface.viewport.frame().blocks.first), at = CGPoint(x: presenter.column(800).left, y: row.block.height - 71)
        let picture = try #require(row.block.pictures.first)
        #expect(picture.src == "sent:f1" && picture.fills && picture.sized && picture.radius == 7 && picture.outline == TranscriptPalette.clear)
        #expect(picture.frame == CGRect(x: at.x + 25, y: at.y + 5, width: 110, height: 61) && picture.over.count == 2)
        #expect(row.block.rects.count == 1 && row.block.text.contains("beds.mov"))
        func over(_ point: CGPoint?) -> [Int] {
            surface.renderer.build(surface.viewport.frame().blocks, document: host.document,
                                   overlay: TranscriptRenderer.Overlay(control: point.flatMap { surface.viewport.control(at: $0) }), scale: 1, width: 800)
            return surface.renderer.imageQuads.map(\.0).filter { $0.kind & 0xFF != 3 }.map { quad in
                paints.firstIndex { SIMD4($0.r, $0.g, $0.b, $0.a) == quad.color } ?? -1
            }
        }
        let rest = over(nil), lit = over(CGPoint(x: at.x + 80, y: CGFloat(row.y) + at.y + 20))
        #expect(rest.first == 2 && Set(rest.dropFirst()) == [3] && rest.count > 1, "\(rest)")
        #expect(lit.first == 4 && Set(lit.dropFirst()) == [5], "\(lit)")
    }

    /// The page measured the line; the picture at its end, and those under it, are drawn here all the same.
    @Test func aLineThePageLaidOutHasThemToo() throws {
        var words = RowFace.Piece([24, 8, 60, 16], 1)
        (words.t, words.px, words.wt) = ("Shed did", 13, 400)
        func block(open: Bool) throws -> (LaidBlock, MacAgentPanePresenter.Column) {
            var item = Self.item([Self.shown("a", 200, 100)], open: open)
            item.face = RowFace(w: 740, h: 32, at: [words], spots: [RowFace.Spot([[0, 0, 698, 32]], press: "toggle")])
            let host = try PaneHost(items: [item]), presenter = try #require(host.document.presenter as? MacAgentPanePresenter)
            return (host.document.laidBlock(0).block, presenter.column(800))
        }
        let (shut, column) = try block(open: false), (open, _) = try block(open: true), top = shut.height - 32
        #expect(shut.pictures.map(\.frame) == [CGRect(x: column.right - 34, y: top + 4, width: 34, height: 24)])
        #expect(open.pictures.map(\.frame) == [CGRect(x: column.proseLeft, y: top + 40, width: 200, height: 100)] && open.height == top + 148)
        #expect(open.controls.last?.action == "press:pic:a" && open.face != nil)
    }
}
#endif

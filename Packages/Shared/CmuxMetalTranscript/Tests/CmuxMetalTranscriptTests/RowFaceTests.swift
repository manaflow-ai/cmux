#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A row as its page laid it out (``RowFace``): a line with an agent's mark or a name's chip in it, a small card. Such a row was drawn
/// from its words alone, on one line and in one colour.
@MainActor @Suite("Rows the page laid out")
struct RowFaceTests {
    /// Slot 0 is clear, as the page's is.
    private static let paints = [RGBA(0, 0, 0, 0), RGBA(hex: 0x111111), RGBA(hex: 0x222222), RGBA(hex: 0x333333), RGBA(hex: 0x444444), RGBA(hex: 0x555555)]

    private static func words(_ words: String, _ r: [Double], _ slot: Int, on: [[Int]]? = nil, _ change: (inout RowFace.Piece) -> Void = { _ in }) -> RowFace.Piece {
        var piece = RowFace.Piece(r, slot)
        (piece.t, piece.px, piece.wt, piece.on) = (words, 13, 400, on)
        change(&piece)
        return piece
    }

    /// "Shed says the beds are wet  2m": a wash under the pointer on the row, a mark with a dot cut out of it, a name that opens a chat
    /// and has a card, an icon that shows only under the pointer, and a time that only says more.
    private static func face(select: Bool? = nil) -> RowFace {
        var wash = RowFace.Piece([0, 0, 300, 24], 0)
        (wash.on, wash.round) = ([[0, 5]], 6)
        var mark = RowFace.Piece([4, 4, 16, 16], 1)
        (mark.d, mark.o, mark.hole) = ("M0 8a8 8 0 1 0 16 0a8 8 0 1 0-16 0z", [1, 1, 0, 0], [14, 14, 4])
        var icon = RowFace.Piece([240, 6, 12, 12], 0)
        (icon.icon, icon.on) = ("tool.read", [[0, 2]])
        var line = RowFace.Piece([0.5, 0.5, 299, 23], 4)
        (line.line, line.round) = (1, 6)
        var name = RowFace.Spot([[24, 4, 30, 16]], press: "press:b1"), time = RowFace.Spot([[210, 4, 24, 16]])
        (name.label, name.card) = ("Open shed's chat", true)
        time.tip = "Today at 9:41"
        // Nothing opens where a selection takes the words.
        var row = RowFace.Spot([[0, 0, 300, 24]], press: select == true ? nil : "toggle")
        row.label = "Show the message"
        return RowFace(w: 740, h: 24, at: [
            wash, line, mark,
            words("Shed", [24, 4, 30, 16], 1, on: [[1, 3]]) { $0.wt = 500 },
            words("says the beds are wet", [58, 4, 130, 16], 2, on: [[0, 1]]) { $0.gap = " " },
            words("2m", [210, 4, 24, 16], 2) { ($0.gap, $0.skip, $0.still, $0.tab) = (" ", true, true, true) },
            icon,
        ], spots: [row, name, time], select: select)
    }

    private static func item(_ face: RowFace, id: String = "f") -> TranscriptItem {
        var item = TranscriptItem(id: id, role: .assistant, kind: .tool, string: "")
        item.face = face
        return item
    }

    private static func host(_ face: RowFace) throws -> PaneHost {
        let host = try PaneHost(items: [item(face)])
        let presenter = try #require(host.document.presenter as? MacAgentPanePresenter)
        presenter.setPaints(paints)
        host.view.refreshPalette()
        return host
    }

    private struct Drawn: Equatable {
        var words: Set<Int> = [], icons: [Int] = [], fills: [Int] = [], lines: [Int] = []
    }

    /// What a frame draws, by the slots of its colours, with the pointer at `point`.
    private func drawn(_ host: PaneHost, at point: CGPoint? = nil) -> Drawn {
        let surface = host.view.surface
        surface.renderer.build(surface.viewport.frame().blocks, document: host.document,
                               overlay: TranscriptRenderer.Overlay(control: point.flatMap { surface.viewport.control(at: $0) }), scale: 1, width: 800)
        func slot(_ color: SIMD4<Float>) -> Int { surface.renderer.palette.paints.firstIndex { SIMD4($0.r, $0.g, $0.b, $0.a) == color } ?? -1 }
        var drawn = Drawn()
        for quad in surface.renderer.instances {
            switch quad.kind & 0xFF {
            case 0: drawn.words.insert(slot(quad.color))
            case 2 where quad.stroke > 0: drawn.lines.append(slot(quad.strokeColor))
            case 2: drawn.fills.append(slot(quad.color))
            case 4: drawn.icons.append(slot(quad.color))
            default: break
            }
        }
        return drawn
    }

    /// Where the row's (0, 0) is in the view.
    private func origin(_ host: PaneHost) throws -> CGPoint {
        let presenter = try #require(host.document.presenter as? MacAgentPanePresenter), row = try #require(host.view.surface.viewport.frame().blocks.first)
        return CGPoint(x: presenter.column(800).left, y: CGFloat(row.y) + row.block.height - 24)
    }

    /// Each part is in its colour at rest and in the one it has with the pointer on what lights it. What is clear is not drawn.
    @Test func eachPartHasTheColourItHasUnderThePointer() throws {
        let host = try Self.host(Self.face()), at = try origin(host)
        #expect(drawn(host) == Drawn(words: [1, 2], icons: [1], fills: [], lines: [4]))
        #expect(drawn(host, at: CGPoint(x: at.x + 280, y: at.y + 12)) == Drawn(words: [1, 2], icons: [1, 2], fills: [5], lines: [4]))
        // The name is on the row too, but the page says of each spot what all of the row looks like.
        #expect(drawn(host, at: CGPoint(x: at.x + 30, y: at.y + 12)) == Drawn(words: [3, 2], icons: [1], fills: [], lines: [4]))
    }

    /// Another theme draws in its own colours with nothing laid out again.
    @Test func anotherThemeIsAnotherTable() throws {
        let host = try Self.host(Self.face()), presenter = try #require(host.document.presenter as? MacAgentPanePresenter)
        _ = drawn(host)
        let height = host.document.totalHeight, light = Self.paints.map { $0.a == 0 ? $0 : RGBA(1 - $0.r, 1 - $0.g, 1 - $0.b, 1) }
        #expect(presenter.setPaints(light) && !presenter.setPaints(light))
        host.view.refreshPalette()
        #expect(host.document.isLaidOut(0) && host.document.totalHeight == height)
        #expect(drawn(host) == Drawn(words: [1, 2], icons: [1], fills: [], lines: [4]))
        #expect(host.view.surface.renderer.palette.paints == light)
    }

    /// Words, icons and boxes stand where the page has them, each run of words on a line of its own in the middle of its box.
    @Test func everyPartIsWhereThePageHasIt() throws {
        let host = try Self.host(Self.face()), at = try origin(host), row = try #require(host.view.surface.viewport.frame().blocks.first), top = CGFloat(row.y)
        #expect(row.block.lines.map(\.origin.x) == [24, 58, 210].map { at.x + $0 })
        for line in row.block.lines { #expect(abs(top + (line.top + line.bottom) / 2 - at.y - 12) <= 0.5) }
        #expect(row.block.icons.map { $0.rect.offsetBy(dx: 0, dy: top) } == [CGRect(x: at.x + 4, y: at.y + 4, width: 16, height: 16), CGRect(x: at.x + 240, y: at.y + 6, width: 12, height: 12)])
        #expect(row.block.rects.map { $0.rect.offsetBy(dx: 0, dy: top) } == [CGRect(x: at.x, y: at.y, width: 300, height: 24), CGRect(x: at.x + 0.5, y: at.y + 0.5, width: 299, height: 23)])
    }

    /// A press on a spot runs what the page says, one that only says more takes none, and the app names the spot the pointer is on.
    @Test func aSpotIsPressedWhereItCanBe() throws {
        let host = try Self.host(Self.face()), at = try origin(host), viewport = host.view.surface.viewport
        var pressed: [String] = []
        host.view.onControl = { pressed.append("\($0) \($1)") }
        for x in [280.0, 30, 220] {
            let point = host.view.inView(CGPoint(x: at.x + x, y: at.y + 12))
            try host.press(point)
            try host.release(point)
        }
        #expect(pressed == ["f toggle", "f press:b1"])
        let pointed = try [280.0, 30, 220].map { try #require(viewport.pointed(at: CGPoint(x: at.x + $0, y: at.y + 12), selection: nil)) }
        #expect(pointed.map(\.spot) == [0, 1, 2])
        #expect(pointed.map(\.action) == ["toggle", "press:b1", nil])
        let anchors = [280.0, 30, 220].map { viewport.anchor(at: CGPoint(x: at.x + $0, y: at.y + 12)) }
        #expect(anchors.map { $0?.pointed.spot } == [nil, 1, nil])
        #expect(anchors[1]?.rect == CGRect(x: at.x + 24, y: at.y + 4, width: 30, height: 16))
    }

    /// A copy has the row's words with what stands between them. Of words a selection takes, those it leaves out are only drawn.
    @Test func aCopyHasTheRowsWords() throws {
        let row = try Self.host(Self.face()), message = try Self.host(Self.face(select: true))
        #expect(row.document.displayText(0) == "Shed says the beds are wet 2m" && message.document.displayText(0) == "Shed says the beds are wet")
        #expect(row.document.isButton(block: 0) && !message.document.isButton(block: 0))
        #expect(drawn(message) == drawn(row))
        try message.click(message.find("beds"), count: 2)
        #expect(message.view.surface.selectedText == "beds")
    }

    /// Find reads the words over all the parts they are in, but for those the page leaves out of it.
    @Test func findReadsAcrossTheParts() throws {
        let host = try Self.host(Self.face())
        let found = ["shed says", "wet", "2m", "wet 2m"].map { words -> Int in
            host.view.setFind(FindTests.find(words))
            return FindTests.draw(host.view).marks.count
        }
        #expect(found[0] > 0 && found[1] == 1 && found[2] == 0 && found[3] == 0, "\(found)")
    }

    /// Words that go on past their box end there: with an ellipsis, or in the middle of what they say. A pane narrower than the page's
    /// column cuts them at its own edge.
    @Test func wordsEndWithTheirBox() throws {
        let long = String(repeating: "water the beds ", count: 40)
        func said(_ end: String, width: CGFloat = 800) throws -> String {
            let host = try Self.host(RowFace(w: 740, h: 20, at: [Self.words(long, [0, 2, 740, 16], 1) { $0.cut = end }]))
            host.view.setFrameSize(NSSize(width: width, height: 600))
            return host.document.displayText(0)
        }
        let dots = try said("…"), plain = try said(""), narrow = try said("…", width: 500)
        #expect(dots.hasSuffix("…") && dots.count < long.count && narrow.hasSuffix("…") && narrow.count < dots.count)
        #expect(long.hasPrefix(plain) && plain.count >= dots.count - 1 && plain.count < long.count)
    }

    /// The alpha of each pixel of `outline` drawn `size` large, as # (opaque), - (part) and . (clear).
    private func pixels(_ outline: IconOutline, _ size: Int) throws -> [String] {
        let image = try #require(GlyphAtlas.draw(outline, CGSize(width: size, height: size), 1)), data = try #require(image.dataProvider?.data as Data?)
        return (0..<size).map { row in
            String((0..<size).map { column -> Character in
                let alpha = data[row * image.bytesPerRow + column * 4 + 3]
                return alpha > 240 ? "#" : alpha < 16 ? "." : "-"
            })
        }
    }

    /// An agent's mark is round where the page draws it round, its badge's room cut out of it; a line along a path is no fill of it, and
    /// a shape in a shape is a hole by the even-odd rule.
    @Test func anOutlineIsThePagesShape() throws {
        var disc = IconOutline(path: "M0 8a8 8 0 1 0 16 0a8 8 0 1 0-16 0z", scale: CGSize(width: 1, height: 1), origin: .zero)
        let whole = try pixels(disc, 16)
        #expect(whole[8] == "################" && whole[0].hasPrefix("...") && whole[0].hasSuffix("...") && whole[0].contains("#"))
        disc.hole = CGRect(x: 8, y: 8, width: 8, height: 8)
        let cut = try pixels(disc, 16)
        #expect(cut[..<8] == whole[..<8] && cut[12].hasSuffix("........") && cut[12].prefix(8) == whole[12].prefix(8))
        var square = IconOutline(path: "M2 2h8v8h-8z", scale: CGSize(width: 1, height: 1), origin: .zero)
        #expect(try pixels(square, 12)[6] == "..########..")
        square.line = 2
        #expect(try pixels(square, 12)[6] == ".##......##.")
        var ring = IconOutline(path: "M0 0h8v8h-8zM2 2h4v4h-4z", scale: CGSize(width: 1, height: 1), origin: .zero)
        #expect(try pixels(ring, 8)[4] == "########")
        ring.evenOdd = true
        #expect(try pixels(ring, 8)[4] == "##....##")
        // The atlas keeps each apart.
        #expect(Set([disc, square, ring].map(\.name)).count == 3)
    }

    /// Both ways round an oval, the short and the long, with flags that touch the number after them, and one too small to reach.
    @Test func anArcGoesTheWayItsFlagsSay() {
        func box(_ path: String) -> [Double] {
            let box = SVGPath.path(path).boundingBoxOfPath
            return [box.minX, box.minY, box.maxX, box.maxY].map { (Double($0) * 100).rounded() / 100 }
        }
        #expect(box("M0 5A5 5 0 0 1 10 5") == [0, 0, 10, 5])
        #expect(box("M0 5A5 5 0 0 0 10 5") == [0, 5, 10, 10])
        #expect(box("M5 0a5 5 0 015 5") == [5, 0, 10, 5])
        #expect(box("M5 0a5 5 0 105 5") == [0, 0, 10, 10])
        #expect(box("M0 5A1 1 0 0 1 10 5") == [0, 0, 10, 5])
        #expect(box("M0 5A5 10 90 0 1 20 5") == [0, 0, 20, 5])
    }
}
#endif

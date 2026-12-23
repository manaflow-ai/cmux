#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Metal
import QuartzCore
import Testing

/// Comments on a reply's words ("Add to chat"): the button on a selection, the numbered marks and what they say, at the view's event
/// boundary. The page draws none of them over its hidden transcript, so with Metal only there was no way to comment.
@MainActor @Suite("Comments on a reply's words")
struct ReplyNoteTests {
    private static let table = PageTable(align: nil, head: ["Bed", "Shade"], rows: [["South", "none"], ["North", "full"]])
    private static let blocks: [PageBlock] = [
        .paragraph(["Water ", PageSpan("daily", f: 1), " with ", PageSpan("can()", f: 8), " by ", PageSpan("the guide", href: "https://example.com/beds"), "."]),
        PageReplyTests.code("let rows = 4"),
        .list(first: 1, items: [PageListItem("Oak 🌱 grows"), PageListItem("Ash", children: [.quote([.paragraph("Said once")])])]),
        .table(table), .heading(2, "Then rest"), .paragraph(["Beans", PageSpan("1", chip: "note"), " and peas."]), .notes([PageNote(n: 1, i: "Broad ones.")]),
    ]
    /// All its words as the page counts them: no code, no list numbers, nothing between two blocks or two cells.
    private static let words = "Water daily with can() by the guide.Oak 🌱 growsAshSaid onceBedShadeSouthnoneNorthfullThen rest"

    private func chat(_ blocks: [PageBlock] = Self.blocks, _ more: [TranscriptItem] = []) throws -> PaneHost {
        let host = try PaneHost(items: [TranscriptItem(id: "a", role: .assistant, kind: .text, rich: PageReply(blocks).rich)] + more)
        host.view.setNotes([], button: "Add to chat")
        return host
    }

    private static func beds(_ count: Int) -> [PageBlock] { (1...count).map { PageBlock.paragraph(PageWords([PageSpan("Bed \($0) is wet.")])) } }

    private func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

    private func frame(_ host: PaneHost) {
        host.view.surface.needsDraw = true
        host.view.surface.drawIfNeeded(layer: CAMetalLayer(), showsIndicator: false)
    }

    private func shown(_ host: PaneHost) -> [NoteBoard.Shown] {
        frame(host)
        return host.view.surface.notes.shown
    }

    private func button(_ host: PaneHost) -> CGRect? { shown(host).first { $0.target == .button }?.frame }

    private func middle(_ box: CGRect, _ host: PaneHost) -> CGPoint { host.view.inView(CGPoint(x: box.midX, y: box.midY)) }

    /// Where `text` is, first to last letter.
    private func letters(_ text: String, _ host: PaneHost) throws -> TranscriptSelection {
        TranscriptSelection(anchor: try host.find(text), focus: try host.end(of: text))
    }

    /// Places are the page's, both ways: UTF-16 units of the reply's words alone.
    @Test(arguments: ["Water", "daily", "can()", "the guide", "Oak", "🌱", "grows", "Ash", "Said once", "Shade", "South", "full", "Then rest"])
    func aPlaceIsCountedInTheRepliesWords(text: String) throws {
        let host = try chat(), selection = try letters(text, host), range = (Self.words as NSString).range(of: text)
        let words = try #require(host.document.notable(selection))
        #expect(words.id == "a" && words.words == range.location..<NSMaxRange(range))
        #expect(host.document.selection(of: words.words, ofItem: 0) == selection)
    }

    /// Over a code card and into a table a selection counts neither the code nor what is between the cells.
    @Test func aSelectionOverACodeCardSkipsIt() throws {
        let host = try chat(), counted = Self.words as NSString
        let selection = TranscriptSelection(anchor: try host.end(of: "South"), focus: try host.find("guide"))
        let words = try #require(host.document.notable(selection)).words
        #expect(words == counted.range(of: "guide").location..<NSMaxRange(counted.range(of: "South")))
        #expect(host.document.selection(of: 0..<counted.length + 100, ofItem: 0) == nil)
        // A place in the code is the one after the last word before it.
        let intoCode = TranscriptSelection(anchor: try host.find("guide"), focus: try host.end(of: "rows"))
        #expect(host.document.notable(intoCode)?.words.upperBound == counted.range(of: "guide.").location + 6)
    }

    /// Which selections it is offered on: those with all their words in one reply (webviews `textAnchor.ts` `selectionCandidate`).
    @Test func onlyWordsOfOneReplyCanHaveOne() throws {
        let prompt = TranscriptItem(id: "u", role: .user, kind: .text, rich: PageReply([.paragraph("And the moss?")]).rich)
        let other = TranscriptItem(id: "b", role: .assistant, kind: .text, rich: PageReply([.paragraph("Moss needs none.")]).rich)
        let file = TranscriptItem(id: "f", role: .assistant, kind: .text, rich: PageReply([.paragraph(["See ", PageReplyTests.path("notes.md"), " first."])]).rich)
        let host = try chat(Self.blocks, [prompt, other, file]), document = host.document
        for text in ["And the moss?", "let rows", "notes.md"] {
            let selection = try letters(text, host)
            #expect(document.notable(selection) == nil, "\(text)")
        }
        let beside = try letters("See ", host), two = TranscriptSelection(anchor: try host.find("peas"), focus: try host.end(of: "needs"))
        #expect(document.notable(beside)?.id == "f" && document.notable(two) == nil)
        // A drag that ran on over nothing of the next row is still of this one.
        let past = TranscriptSelection(anchor: try host.find("needs none"), focus: TranscriptPosition(block: document.firstBlock(ofItem: 3), index: 0))
        let end = try host.end(of: "needs none.")
        #expect(document.notable(past)?.id == "b" && document.notable(past)?.selection.upper == end)
        let blank = TranscriptSelection(anchor: try host.find("Water", offset: 5), focus: try host.find("Water", offset: 6))
        #expect(document.notable(blank) == nil && document.notable(TranscriptSelection(anchor: end, focus: end)) == nil)
    }

    /// The button stands 8 over what is selected once the pointer let go, 28 tall, in the middle of it. A press on it leaves the
    /// selection until its release, which tells the host the words and what a copy of them is.
    @Test func theButtonAddsTheSelectedWords() throws {
        // Low enough for it to be over them.
        let host = try chat([.paragraph("First."), .paragraph("Second."), .paragraph("Third."), .paragraph("Water the south bed.")])
        var told: [TranscriptNoteEvent] = []
        host.view.onNote = { told.append($0) }
        let start = try host.point(host.find("the south"))
        try host.press(start)
        #expect(button(host) == nil)
        try host.release(start)
        try host.drag(from: host.find("the south"), to: host.end(of: "south"))
        let box = try #require(button(host)), selection = try #require(host.view.surface.selection)
        let place = try #require(host.view.surface.viewport.place(of: selection, on: host.view.surface.viewport.frame().blocks))
        #expect(place.words.count == 1 && place.box.height == 17)
        #expect(box.height == 28 && near(box.maxY, place.box.minY - 8) && near(box.midX, place.box.midX))

        let at = middle(box, host)
        told = []
        try host.press(at)
        #expect(told.isEmpty && host.view.surface.selection == selection)
        // Off it again is no press.
        try host.release(CGPoint(x: at.x, y: at.y + 200))
        #expect(told.isEmpty && host.view.surface.selection == selection)
        try host.press(at)
        try host.release(at)
        guard told.count == 1, case .add(let words, let text) = told[0] else { Issue.record("told \(told)"); return }
        let before = ("First.Second.Third.Water " as NSString).length
        #expect(words.id == "a" && words.words == before..<before + 9 && text == "the south")
        #expect(host.view.surface.selection == nil && button(host) == nil)
    }

    /// Near the view's top it stands under the words, and stays on its side while the reader scrolls.
    @Test func theButtonKeepsItsSide() throws {
        let host = try chat([.paragraph("Water the south bed.")] + Self.beds(60))
        let viewport = host.view.surface.viewport
        viewport.setOffset(0, byReader: true)
        viewport.setOffset(max(0, Double(try host.point(host.find("south")).y) - 20), byReader: true)
        try host.click(host.find("south", offset: 1), count: 2)
        func place() throws -> CGRect {
            let selection = try #require(host.view.surface.selection)
            return try #require(viewport.place(of: selection, on: viewport.frame().blocks)).box
        }
        let under = try #require(button(host)), top = try place()
        #expect(near(under.minY, top.maxY + 8))
        viewport.setOffset(300, byReader: true)
        try host.click(host.find("Bed 12", offset: 1), count: 2)
        let over = try #require(button(host)), words = try place()
        #expect(near(over.maxY, words.minY - 8))
        viewport.setOffset(300 + Double(over.minY) + 10, byReader: true)
        let later = try #require(button(host)), moved = try place()
        #expect(later.minY < 0 && near(later.maxY, moved.minY - 8))
        // No words for the button: none is drawn.
        host.view.setNotes([], button: "")
        #expect(button(host) == nil)
    }

    /// A comment's mark stands at the end of its words, half its height over them; under the pointer it grows and says the comment. A press
    /// on it is not one on the words under it.
    @Test func aCommentsMarkSaysItAndOpensIt() throws {
        let host = try chat([.paragraph("First."), .paragraph("Second."), .paragraph("Water the south bed.")])
        let at = ("First.Second.Water the south" as NSString).length
        let note = TranscriptNote(id: "n1", number: "1", label: "Annotation 1", items: ["a", "a:fold"], words: at - 5..<at, comment: "Which\nbed?")
        host.view.setNotes([note], button: "Add to chat")
        var told: [TranscriptNoteEvent] = []
        host.view.onNote = { told.append($0) }
        let marks = shown(host)
        #expect(marks.count == 1 && marks.first?.target == .mark("n1"))
        let mark = try #require(marks.first).frame, end = try letters("south", host)
        let place = try #require(host.view.surface.viewport.place(of: end, on: host.view.surface.viewport.frame().blocks)).box
        #expect(mark.size == CGSize(width: 25, height: 25) && near(mark.midX, place.maxX) && near(mark.midY, place.minY - 12.5))
        #expect(host.view.surface.notes.washed.isEmpty)

        host.view.hoverNote(at: CGPoint(x: mark.midX, y: mark.midY))
        let hovered = shown(host)
        #expect(hovered.count == 2 && hovered.last?.target == nil)
        let preview = try #require(hovered.last).frame
        #expect(preview.height == 32 && (near(preview.maxY, mark.minY - 12) || near(preview.minY, mark.maxY + 12)))
        host.view.surface.notes.still = true
        frame(host)
        let grown = try #require(host.view.surface.notes.shown.first).card.rects.map(\.rect.height).max()
        // The mark and the line around it, 1.08 times as large.
        #expect(grown.map { near($0, (25 + 2) * 1.08) } == true)

        try host.press(middle(mark, host))
        try host.release(middle(mark, host))
        guard told.count == 2, case .pressed(let item, let id) = told[0], case .open(let opens) = told[1] else { Issue.record("told \(told)"); return }
        #expect(item == nil && id == "n1" && opens == "n1")
        // Open, it washes its words and says nothing more under the pointer.
        var open = note
        open.isOpen = true
        host.view.setNotes([open], button: "Add to chat")
        #expect(shown(host).count == 1 && host.view.surface.notes.washed == [end])
        let opened = try #require(host.view.surface.notes.open)
        #expect(opened.id == "n1" && opened.place.box == place && near(opened.mark.x, mark.midX) && near(opened.mark.y, mark.midY))
        // A press beside it, which may close its editor, says where.
        told = []
        try host.click(host.find("Second"), count: 1)
        guard told.count == 1, case .pressed(let row, let none) = told[0] else { Issue.record("told \(told)"); return }
        #expect(row == "a" && none == nil)
    }

    /// It keeps to its words when rows come over them, and goes with them when they are off screen.
    @Test func aMarkGoesWithItsWords() throws {
        let host = try chat([.paragraph("Water the south bed.")])
        host.view.setNotes([TranscriptNote(id: "n1", number: "1", label: "", items: ["a"], words: 10..<15)], button: "")
        let mark = try #require(shown(host).first).frame
        let rows = (1...80).map { TranscriptItem(id: "r\($0)", role: .assistant, kind: .text, rich: PageReply([.paragraph("Wet.")]).rich) }
        host.view.setItems(rows + [TranscriptItem(id: "a", role: .assistant, kind: .text, rich: PageReply([.paragraph("Water the south bed.")]).rich)])
        host.view.surface.viewport.scrollToBottom()
        let south = try letters("south", host), viewport = host.view.surface.viewport
        let words = try #require(viewport.place(of: south, on: viewport.frame().blocks)).box, moved = try #require(shown(host).first).frame
        #expect(near(moved.midY, words.minY - 12.5) && near(moved.midX, mark.midX))
        host.view.surface.viewport.setOffset(0, byReader: true)
        #expect(shown(host).isEmpty)
    }

    /// The host shows a comment's words: in the middle of the view, washed for 1.2 seconds.
    @Test func theHostShowsAComment() throws {
        let host = try chat(Self.beds(200)), surface = host.view.surface
        let text = (1...200).map { "Bed \($0) is wet." }.joined() as NSString, range = text.range(of: "Bed 120")
        let now = CACurrentMediaTime()
        #expect(!surface.showNote(3..<7, inItem: ["b"], flash: true, now: now))
        #expect(surface.showNote(range.location..<NSMaxRange(range), inItem: ["a:fold", "a"], flash: true, now: now))
        frame(host)
        let words = try letters("Bed 120", host)
        let place = try #require(surface.viewport.place(of: words, on: surface.viewport.frame().blocks)).box
        #expect(abs(place.midY - 300) < 4 && surface.notes.washed == [words] && surface.notes.isMoving)
        surface.notes.frame(surface.viewport.frame().blocks, rests: nil, width: 800, now: now + 1.21)
        #expect(surface.notes.washed.isEmpty && !surface.notes.isMoving)
    }

    /// The marks and the button are in VoiceOver's list, and a press there is the same.
    @Test func voiceOverHasThem() throws {
        let host = try chat([.paragraph("First."), .paragraph("Second."), .paragraph("Water the south bed.")])
        host.view.setNotes([TranscriptNote(id: "n1", number: "1", label: "Annotation 1", items: ["a"], words: 0..<5)], button: "Add to chat")
        try host.click(host.find("south", offset: 1), count: 2)
        frame(host)
        #expect(host.view.surface.noteButtons.map(\.label) == ["Annotation 1", "Add to chat"])
        let labels = (host.view.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
        #expect(labels.contains("Annotation 1") && labels.contains("Add to chat"))
    }

    /// Everything of them is drawn after the pictures, over them, and the wash under the letters.
    @Test func theyAreOverEverythingElse() throws {
        let host = try chat([.paragraph("First."), .paragraph("Second."), .paragraph("Water the south bed.")])
        host.view.setNotes([TranscriptNote(id: "n1", number: "1", label: "", items: ["a"], words: 0..<5, isOpen: true)], button: "Add to chat")
        try host.click(host.find("south", offset: 1), count: 2)
        frame(host)
        let renderer = host.view.surface.renderer, wash = renderer.color(MacColor.noteWash.index)
        let washed = try #require(renderer.instances.firstIndex { $0.kind & 0xFF == 2 && $0.color == wash })
        let letters = try #require(renderer.instances.firstIndex { $0.kind & 0xFF == 0 })
        #expect(washed < letters)
        // The mark, the line around it and its number; the button's two shadows, fill, two lines and words.
        #expect(renderer.above.filter { $0.kind == 2 }.count == 2 + 3 && renderer.above.filter { $0.kind == 5 }.count == 2)
        #expect(renderer.above.filter { $0.kind == 0 }.count >= 1 + "Addtochat".count)
        let shadows = renderer.above.filter { $0.kind == 5 }, box = try #require(button(host)), top = TranscriptRenderer.whole(Float(box.minY))
        let across = TranscriptRenderer.whole(Float(box.maxX)) - TranscriptRenderer.whole(Float(box.minX))
        // A blur of 14 is a sigma of 7, drawn as far as three of those: 4 down, of a box 4 smaller all round. Then one of 6, 2 down.
        let wide = try #require(shadows.first), near = try #require(shadows.last)
        #expect(wide.stroke == 7 && wide.size == SIMD2(across - 8 + 42, 28 - 8 + 42) && wide.origin.y == top + 4 + 4 - 21 && wide.radius == 4)
        #expect(near.stroke == 3 && near.size == SIMD2(across + 18, 28 + 18) && near.origin.y == top + 2 - 9)
    }

    /// The red of `card`'s pixels, a row after the other, drawn at `at` over the page.
    private func pixels(_ part: NotePart, at: CGPoint, dark: Bool = false) throws -> [[Int]] {
        let host = try chat(), renderer = host.view.surface.renderer, width = 200, height = 100
        let card = try #require(host.document.presenter.drawn(part, context: host.document.context))
        renderer.palette = host.document.presenter.palette(dark: dark)
        renderer.atlas.reset(scale: 1)
        renderer.instances = []
        renderer.above = []
        renderer.put(card, at: at, shift: 0, scale: 1)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let texture = try #require(renderer.device.makeTexture(descriptor: descriptor)), commands = try #require(renderer.encode(into: texture))
        commands.commit()
        commands.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return (0..<height).map { y in (0..<width).map { x in Int(bytes[(y * width + x) * 4 + 2]) } }
    }

    private func near(_ got: [Int], _ page: [Int], _ by: Int) -> Bool { got.count == page.count && zip(got, page).allSatisfy { abs($0 - $1) <= by } }

    /// A preview's pixels are the page's (verify/react-notes.md on 5df53f70, light-preview-short): its lines, its two shadows, its round
    /// corner, with its box on whole pixels though it stands at 24.75.
    @Test func aPreviewHasThePagesPixels() throws {
        let light = try pixels(.preview("Check the frost date"), at: CGPoint(x: 24.75, y: 20))
        #expect(near((19...26).map { light[38][$0] }, [251, 251, 250, 248, 246, 211, 218, 254], 1))
        #expect(near((18...21).map { light[$0][110] }, [251, 219, 218, 254], 1))
        #expect(near((50...64).map { light[$0][110] }, [254, 218, 198, 234, 240, 243, 244, 246, 247, 249, 250, 251, 252, 252, 253], 2))
        // The corner's curve: the row of its outer line.
        #expect(near((29...36).map { light[19][$0] }, [243, 232, 223, 220, 220, 220, 220, 220], 4))
        let dark = try pixels(.preview("Check the frost date"), at: CGPoint(x: 24.75, y: 20), dark: true)
        #expect(near((19...23).map { dark[$0][110] }, [30, 89, 53, 53, 53], 1))
        #expect(near((50...54).map { dark[$0][110] }, [53, 89, 28, 29, 30], 1))
    }

    /// A tooltip's are too (verify/react-tooltips.md, T-copy and TD-copy): its inner line is a pixel in, inside its border.
    @Test func aTooltipHasThePagesPixels() throws {
        let light = try pixels(.tip("Copy"), at: CGPoint(x: 24, y: 20))
        #expect(near((19...26).map { light[32][$0] }, [251, 251, 250, 248, 213, 254, 218, 254], 1))
        #expect(near((18...22).map { light[$0][48] }, [251, 219, 254, 218, 254], 1))
        #expect(near((41...50).map { light[$0][48] }, [254, 218, 254, 198, 234, 240, 243, 245, 246, 248], 2))
        #expect(near((28...33).map { light[19][$0] }, [243, 232, 224, 220, 220, 220], 4))
        #expect(near((25...31).map { light[21][$0] }, [243, 220, 240, 250, 235, 224, 218], 4))
        let dark = try pixels(.tip("Copy"), at: CGPoint(x: 24, y: 20), dark: true)
        #expect(near((22...26).map { dark[32][$0] }, [30, 29, 53, 89, 53], 1))
        #expect(near((25...31).map { dark[21][$0] }, [30, 30, 43, 57, 72, 83, 89], 4))
    }

    /// A mark's are too (light-M-a-mk): 24 whole pixels and a quarter of one at each side, its lower left corner nearly square, whatever
    /// fraction it stands at.
    @Test(arguments: [CGPoint(x: 24.25, y: 24), CGPoint(x: 24.75, y: 24.9)]) func aMarkHasThePagesPixels(at: CGPoint) throws {
        let rows = try pixels(.mark("1", grown: 0), at: at)
        #expect(near((23...26).map { rows[37][$0] }, [254, 191, 0, 0], 2))
        #expect(near((47...50).map { rows[37][$0] }, [0, 0, 194, 254], 2))
        #expect(near((25...29).map { rows[28][$0] }, [254, 254, 238, 6, 0], 6))
        #expect(near((24...27).map { rows[30][$0] }, [254, 254, 146, 0], 4))
        #expect(near((44...47).map { rows[46][$0] }, [47, 238, 254, 254], 6))
        #expect(near((23...26).map { rows[47][$0] }, [254, 248, 22, 0], 32))
        #expect(near((48...50).map { rows[$0][36] }, [0, 191, 254], 2))
        // Its number stands on the 18th row.
        let ink = (30...46).filter { y in rows[y][34...41].contains { $0 > 128 } }
        #expect(ink.first == 34 && ink.last == 41)
    }
}

/// Where a mark, its preview and marks side by side go: the vectors of the page's own tests (webviews `markerLayout.test.ts`,
/// `markerClearance.test.ts`, `annotation-preview.test.ts`).
@Suite("Where a comment's mark goes")
struct NotePlacesTests {
    private static let above = CGRect(x: 32, y: 90, width: 358, height: 26)
    private static let first = CGRect(x: 32, y: 126, width: 493, height: 26)
    private static let second = CGRect(x: 32, y: 148.75, width: 433, height: 26)
    private static let ends = CGRect(x: 342, y: 148.75, width: 123, height: 26)

    private func spot(_ lines: [CGRect], _ words: CGRect, _ end: CGFloat, _ limit: CGFloat = 600) -> CGPoint {
        NotePlaces.spot(lines, words: [words], end: end, limit: limit)
    }

    @Test func itKeepsOffTheLineOverIt() {
        let lines = [Self.above, Self.first, Self.second]
        #expect(spot([Self.second], Self.ends, 465) == CGPoint(x: 465, y: 136.25))
        let inside = spot(lines, CGRect(x: 100, y: 126, width: 40, height: 26), 140)
        #expect(abs(inside.x - 140) <= 24 && inside.y - 12.5 >= 116 - 1 - 24 && inside.y > 113.5)
        let after = spot(lines, Self.ends, 465)
        #expect(after.x > 465 && after.x <= 489 && abs(after.y - 161.75) < 0.01)
        // With no room at the side.
        #expect(abs(spot(lines, Self.ends, 465, 470).x - 465) <= 24)
    }

    @Test func marksThatTouchStandSideBySide() {
        func xs(_ marks: [(CGFloat, CGFloat)], _ width: CGFloat = 600) -> [CGFloat] {
            let places = marks.map { CGPoint(x: $0.0, y: $0.1) }
            return NotePlaces.spread(places, width: width).map { $0.x }
        }
        #expect(xs([(300, 100), (300, 100)]) == [300, 327] && xs([(310, 102), (300, 100)]) == [327, 300])
        #expect(xs([(200, 100), (205, 100), (210, 100), (205, 140)]) == [200, 227, 254, 205])
        #expect(xs([(980, 100), (980, 100)], 1000) == [980, 987.5])
    }

    @Test func aPreviewStaysInTheView() {
        func at(_ x: CGFloat, _ y: CGFloat, _ wide: CGFloat) -> CGPoint { NotePlaces.preview(CGPoint(x: x, y: y), size: CGSize(width: wide, height: 32), width: 800) }
        #expect(at(400, 200, 120) == CGPoint(x: 340, y: 143.5) && at(790, 200, 120).x == 664 && at(10, 200, 120).x == 16)
        #expect(at(400, 20, 294) == CGPoint(x: 253, y: 44.5))
    }
}
#endif

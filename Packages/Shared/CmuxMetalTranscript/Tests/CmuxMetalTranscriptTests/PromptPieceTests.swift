#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What a prompt was sent with stands where React's page draws it, as measured on 768eb1fe (verify react-prompt-pieces.md): the
/// column is 754 wide, 30 to 784, and a prompt's row starts 32 under the view's top. Up to a9887e94 none of it was drawn, and a
/// long prompt showed whole.
@MainActor @Suite("What a prompt was sent with")
struct PromptPieceTests {
    static func item(_ md: String = "[]", over: String = "[]", id: String = "ask") throws -> TranscriptItem {
        let reply = try JSONDecoder().decode(PageReply.self, from: Data(md.utf8)), bands = try JSONDecoder().decode([PageBand].self, from: Data(over.utf8))
        return TranscriptItem(id: id, role: .user, kind: .text, rich: reply.prompt(under: bands))
    }

    static func view(_ item: TranscriptItem, width: CGFloat = 800) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 1200))
        view.setItems([item, TranscriptItem(id: "answer", role: .assistant, kind: .text, rich: PageReply([.paragraph("Done.")]).rich)])
        return view
    }

    /// Everything a prompt draws, from its bubble's top left corner; from its row's in the column when it has no bubble.
    struct Drawn {
        var bubble: CGRect?
        var lines: [(top: Double, baseline: Double)] = [], words: [(ink: ColorIndex, x: Double, y: Double)] = []
        var rects: [PlacedRect] = [], icons: [PlacedIcon] = [], pictures: [PlacedPicture] = [], controls: [PlacedControl] = []
        /// How far under the prompt's top the next row is: 32 under its foot.
        var next: Double = 0

        @MainActor init(_ view: MetalTranscriptNSView) {
            let document = view.surface.document
            for index in document.itemRange(ofItem: 0) {
                let laid = document.laidBlock(index).block, top = CGFloat(document.top(of: index))
                for rect in laid.rects where rect.color == MacColor.bubble.index { bubble = bubble?.union(rect.rect.offsetBy(dx: 0, dy: top)) ?? rect.rect.offsetBy(dx: 0, dy: top) }
            }
            let origin = bubble?.origin ?? CGPoint(x: 30, y: 32)
            for index in document.itemRange(ofItem: 0) {
                let laid = document.laidBlock(index).block, dx = -origin.x, dy = CGFloat(document.top(of: index)) - origin.y
                lines += laid.lines.map { (top: Double($0.top + dy), baseline: Double($0.origin.y + dy)) }
                words += document.inked(laid.glyphs).map { (ink: $0.color, x: Double(CGFloat($0.x) + dx), y: Double(CGFloat($0.y) + dy)) }
                rects += laid.rects.filter { $0.color != MacColor.bubble.index }.map { var rect = $0; rect.rect = rect.rect.offsetBy(dx: dx, dy: dy); return rect }
                icons += laid.icons.map { var icon = $0; icon.rect = icon.rect.offsetBy(dx: dx, dy: dy); return icon }
                pictures += laid.pictures.map { var picture = $0; picture.frame = picture.frame.offsetBy(dx: dx, dy: dy); return picture }
                controls += laid.controls.map { var control = $0; control.rect = control.rect.offsetBy(dx: dx, dy: dy); return control }
            }
            next = document.top(of: document.itemRange(ofItem: 1).lowerBound)
        }

        func plates(_ color: MacColor) -> [CGRect] { rects.filter { $0.color == color.index }.map(\.rect) }
        /// Where words in `ink` stand, each line once.
        func baselines(_ ink: MacColor) -> [Double] { Set(words.filter { $0.ink == ink.index }.map { ($0.y * 1000).rounded() / 1000 }).sorted() }
    }

    static func drawn(_ md: String = "[]", over: String = "[]") throws -> Drawn { Drawn(try view(try item(md, over: over))) }

    static func near(_ rect: CGRect?, _ x: Double, _ y: Double, _ width: Double, _ height: Double, by room: Double = 0.4) -> Bool {
        guard let rect else { return false }
        return abs(rect.minX - x) < room && abs(rect.minY - y) < room && abs(rect.width - width) < room && abs(rect.height - height) < room
    }

    static func near(_ values: [Double], _ expected: [Double], by room: Double = 0.1) -> Bool {
        values.count == expected.count && zip(values, expected).allSatisfy { abs($0 - $1) < room }
    }

    static func picture(_ id: String, _ width: Int, _ height: Int) -> String {
        #"{"t":"","piece":{"p":"pic","id":"\#(id)","w":\#(width),"h":\#(height),"label":"The bed","press":"pic:\#(id)"}}"#
    }

    /// Inline code in a bubble stands on the bubble's own wash, a table's too; in a reply on the page's (conversation.css
    /// `.cv-user__bubble .cv-code`). It was lighter than the bubble it is in. A table's buttons are the page's muted ones.
    @Test func codeStandsOnTheBubble() throws {
        let code = #"{"t":"rake","f":8}"#, words = #"{"b":"p","i":["Use the ",\#(code)," first."]}"#
        let table = #"{"b":"t","head":["Tool"],"rows":[[[\#(code)]]]}"#
        let asked = try Self.drawn("[\(words),\(table)]")
        #expect(asked.plates(.bubbleCodeBackground).count == 2 && asked.plates(.inlineCodeBackground).isEmpty)
        #expect(asked.icons.filter { $0.color == MacColor.tableTools.index }.count == 2)
        let reply = try ReplyPictureTests.view("[\(words)]", width: 800).surface.document.laidBlock(0).block
        #expect(reply.rects.contains { $0.color == MacColor.inlineCodeBackground.index } && !reply.rects.contains { $0.color == MacColor.bubbleCodeBackground.index })
    }

    // MARK: Pictures

    /// A picture among the words is in the middle of its line, 4 from what is beside it, and makes the line as tall as it needs.
    @Test func aPictureStandsInItsLine() throws {
        let alone = try Self.drawn(#"[{"b":"w","i":["Look:\n",\#(Self.picture("a", 256, 160)),"\nok."]}]"#)
        #expect(alone.bubble?.size == CGSize(width: 296, height: 229.5) && alone.bubble?.maxX == 784)
        #expect(Self.near(alone.pictures.first?.frame, 20, 34.75, 256, 160, by: 0.01) && alone.pictures.first?.radius == 12)
        #expect(Self.near(alone.lines.map(\.top), [10, 32.75, 196.75]) && Self.near(alone.lines.map(\.baseline), [26, 118.438, 212.75]))
        #expect(alone.controls.map(\.action) == ["press:pic:a"])
        let pair = try Self.drawn(#"[{"b":"w","i":["Two: ",\#(Self.picture("a", 213, 160)),\#(Self.picture("b", 213, 160))]}]"#)
        let left = try #require(pair.pictures.first).frame, right = try #require(pair.pictures.last).frame
        #expect(left.minY == 12 && right.minY == 12 && abs(right.minX - left.maxX - 8) < 0.01)
        #expect(Self.near(pair.lines.map(\.baseline), [95.688]) && pair.bubble?.height == 184)
        // One wider than its line's room is a line down.
        let three = try Self.drawn(#"[{"b":"w","i":["Two: ",\#(Self.picture("a", 213, 160)),\#(Self.picture("b", 213, 160)),\#(Self.picture("c", 213, 160))]}]"#)
        #expect(Self.near(three.pictures.last?.frame, 20, 176, 213, 160, by: 0.01) && three.bubble?.height == 348)
    }

    /// In a narrow column it is smaller as a whole, and no bubble is wider than its share.
    @Test func aPictureFitsANarrowBubble() throws {
        let view = try Self.view(try Self.item(#"[{"b":"w","i":["Look:\n",\#(Self.picture("a", 480, 160))]}]"#), width: 400), drawn = Self.Drawn(view)
        let bubble = try #require(drawn.bubble), frame = try #require(drawn.pictures.first).frame
        #expect(bubble.width <= (400 - 46) * 0.7 + 0.01 && abs(frame.maxX - (bubble.width - 20)) < 1 && abs(frame.width / frame.height - 3) < 0.01)
    }

    /// Sent with nothing else, they stand at the column's edge with no bubble.
    @Test func picturesAloneHaveNoBubble() throws {
        let pieces = #"{"p":"pic","id":"a","w":213,"h":160},{"p":"pic","id":"b","w":213,"h":160}"#
        let drawn = try Self.drawn(over: #"[{"look":"placed","pieces":[\#(pieces)]}]"#)
        #expect(drawn.bubble == nil && drawn.next == 200 && drawn.pictures.count == 2)
        #expect(Self.near(drawn.pictures.first?.frame, 316, 2, 213, 160, by: 0.01) && Self.near(drawn.pictures.last?.frame, 541, 2, 213, 160, by: 0.01))
        let file = try Self.drawn(over: #"[{"look":"placed","pieces":[{"p":"file","icon":"doc","head":"watering-","tail":"notes.md","after":"2.4 kB"}]}]"#)
        #expect(file.next == 72 && Self.near(file.plates(.chipFill).first, 554.234, 2, 199.766, 32))
    }

    /// Over the words they are 6 over the bubble, which keeps its shape.
    @Test func picturesOverTheWordsLeaveTheBubbleAsItIs() throws {
        let words = #"[{"b":"w","i":"Look at the bed."}]"#, plain = try Self.drawn(words)
        let drawn = try Self.drawn(words, over: #"[{"look":"images","pieces":[{"p":"pic","id":"a","w":100,"h":80},{"p":"pic","id":"b","w":100,"h":60}]}]"#)
        #expect(plain.bubble?.height == 42.75 && drawn.bubble == plain.bubble?.offsetBy(dx: 0, dy: 86))
        // Their feet in line, 8 apart, the last at the bubble's edge.
        let frames = drawn.pictures.map(\.frame), edge = try #require(drawn.bubble).width
        #expect(frames.map(\.maxY) == [-6, -6] && frames.map(\.maxX) == [edge - 108, edge])
    }

    /// A picture in a reply's sentence hangs from its line's top, and the words stay up there.
    @Test func aReplysPictureHangsFromItsLine() throws {
        let laid = try #require(try PageReplyTests.laid(try JSONDecoder().decode([PageBlock].self, from: Data(
            #"[{"b":"p","i":["The bed ",{"t":"","pic":{"src":"bed.png","alt":"","w":80,"h":40}}," is dry."]}]"#.utf8))).first)
        let line = try #require(laid.lines.first), picture = try #require(laid.pictures.first)
        #expect(laid.lines.count == 1 && line.bottom - line.top == 52 && line.origin.y - line.top == 16)
        #expect(picture.frame.minY - line.top == 6 && picture.frame.size == CGSize(width: 80, height: 40) && picture.radius == 8)
    }

    /// The app a picture or a file came from is an icon at its corner, which its host is asked for as for a picture.
    @Test func aBadgeSaysTheAppItCameFrom() throws {
        let badge = #""badge":{"id":"icon:com.example.garden","title":"Garden"}"#
        let drawn = try Self.drawn(over: #"[{"look":"images","pieces":[{"p":"pic","id":"a","w":100,"h":80,\#(badge)}]},{"look":"files","pieces":[{"p":"file","icon":"doc","head":"beds.md",\#(badge)}]}]"#)
        let picture = try #require(drawn.pictures.first).frame, chip = try #require(drawn.plates(.chipFill).first)
        #expect(drawn.pictures.map(\.src) == ["sent:a", "sent:icon:com.example.garden", "sent:icon:com.example.garden"])
        #expect(Self.near(drawn.pictures.dropFirst().first?.frame, Double(picture.maxX) - 22, Double(picture.minY) + 6, 16, 16, by: 0.01))
        #expect(Self.near(drawn.pictures.last?.frame, Double(chip.minX) + 17, Double(chip.minY) + 4, 12, 12, by: 0.01))
    }

    // MARK: Files

    static func file(_ icon: String, _ head: String, _ tail: String = "", _ after: String = "", press: String = "") -> String {
        let more = [("tail", tail), ("after", after), ("press", press)].filter { !$0.1.isEmpty }.map { #","\#($0.0)":"\#($0.1)""# }.joined()
        return #"{"t":"","piece":{"p":"file","icon":"\#(icon)","head":"\#(head)"\#(more)}}"#
    }

    @Test func filesStandAmongTheWords() throws {
        let files = [Self.file("doc", "watering-", "notes.md", "2.4 kB"), Self.file("doc", "south-terrace-nightshades-and-tomatoes-rotati", "on-v3.md", "15 byte"),
                     Self.file("folder", "seed-trays/"), Self.file("key", "greenhouse-inv", "ented.pem", "94 byte"), Self.file("archive", "seed-catal", "ogue.zip", "3.8 kB")]
        let drawn = try Self.drawn(#"[{"b":"w","i":["PP4 files:",\#(files.joined(separator: ",")),"\nend of files."]}]"#), chips = drawn.plates(.chipFill)
        #expect(drawn.bubble?.height == 150.75 && chips.count == 5)
        let page = [(80.375, 12.0, 199.766), (20, 48, 340), (368, 48, 111.469), (20, 84, 254.625), (282.625, 84, 201.547)]
        for (chip, at) in zip(chips, page) { #expect(Self.near(chip, at.0, at.1, at.2, 32), "\(chip), not at \(at)") }
        #expect(drawn.icons.map(\.name) == [MacAgentPaneMarks.icon("file"), MacAgentPaneMarks.icon("file"), MacAgentPaneMarks.icon("folder"), GlyphAtlas.keyFile, GlyphAtlas.archiveFile])
        #expect(zip(drawn.icons, chips).allSatisfy { $0.rect == CGRect(x: $1.minX + 8, y: $1.minY + 8, width: 16, height: 16) })
        // A name's line is 20.625 down its chip, its size's 1 higher; a cut name's end stays at the chip's end.
        #expect(Self.near(drawn.baselines(.softInk), [31.625, 67.625, 103.625]))
        #expect(Self.near(drawn.baselines(.text), [31.688, 32.625, 68.625, 104.625, 134]))
        let size = try #require(drawn.words.filter { $0.ink == MacColor.softInk.index && abs($0.y - 67.625) < 0.1 }.map(\.x).min())
        #expect(abs(size - 313.828) < 1)
        #expect(drawn.controls.isEmpty)
    }

    /// A file that opens is a button; its text is under it, as typed, and the words go on after that.
    @Test func anOpenedFilesTextIsUnderIt() throws {
        let drawn = try Self.drawn(#"[{"b":"w","i":["Read it: ",\#(Self.file("doc", "sowing-", "notes.txt", "121 byte", press: "file:0"))]},{"b":"paste","t":"Beds:\n  north\n  south\nDone"},{"b":"w","i":"Then sow."}]"#)
        #expect(drawn.controls.map(\.action) == ["press:file:0"] && drawn.controls.first?.hover == MacColor.pieceHover.index)
        #expect(Self.near(Array(drawn.lines.map(\.baseline).dropFirst()), [62, 84.75, 107.5, 130.25, 153]))
        #expect(drawn.bubble?.height == CGFloat(169.75))
    }

    @Test func aPasteSaysWhoseItIs() throws {
        let drawn = try Self.drawn(#"[{"b":"w","i":"My own line, theirs is below."},{"b":"paste","label":"Pasted from Codex","t":"From Codex:\nHandoff.\n\nDo not water."}]"#)
        #expect(Self.near(drawn.lines.map(\.baseline), [26, 72.75, 95.5, 118.25, 141]) && Self.near(drawn.baselines(.muted), [46.75]))
        let icon = try #require(drawn.icons.first)
        #expect(icon.name == MacAgentPaneMarks.icon("agent.bot") && icon.rect == CGRect(x: 16, y: 36.75, width: 12, height: 12))
    }

    // MARK: Clips, picks, notes

    @Test func aClipHasItsPlayMarkAndLengthOverItsStill() throws {
        let clip = #"{"p":"clip","id":"still","w":284,"h":160,"label":"beds.mov","time":"0:04","press":"clip:0"}"#
        let view = try Self.view(try Self.item(#"[{"b":"w","i":"A video"},{"b":"strip","look":"images","pieces":[\#(clip)]}]"#)), drawn = Self.Drawn(view)
        #expect(drawn.bubble?.size == CGSize(width: 316, height: 208.75) && Self.near(drawn.pictures.first?.frame, 16, 38.75, 284, 160, by: 0.01))
        let laid = try #require(view.surface.document.itemRange(ofItem: 0).map { view.surface.document.laidBlock($0).block }.flatMap(\.pictures).first)
        let plates = laid.over.compactMap { part -> CGRect? in if case .rect(let rect) = part { rect.rect.offsetBy(dx: -laid.frame.minX, dy: -laid.frame.minY) } else { nil } }
        #expect(plates.count == 2 && Self.near(plates.first, 126, 64, 32, 32, by: 0.01) && Self.near(plates.last, 243.75, 137.2, 34.25, 16.8))
        // They are drawn after the still, with it: nothing else is over a picture. Before it is here they show alone.
        let surface = view.surface
        func quads() -> [QuadInstance] {
            surface.renderer.build(surface.viewport.frame().blocks, document: surface.document, overlay: .init(), scale: 2, width: 800)
            return surface.renderer.imageQuads.map(\.0)
        }
        let waiting = quads()
        #expect(waiting.filter { $0.kind == 2 }.count == 2 && waiting.filter { $0.kind == 0 }.count == 4 && !waiting.contains { $0.kind == 3 })
        surface.setPicture(try ReplyPictureTests.picture(40, 40), size: CGSize(width: 284, height: 160), for: RichPicture.sent("still"))
        let shown = quads()
        #expect(shown.count == waiting.count + 2 && shown.first?.kind == 3)
        // The still is cut to the tile's shape, not squeezed.
        #expect(abs((shown.first?.uv.w ?? 0) - 160 / 284) < 0.001)
    }

    @Test func aPickIsItsElementOverWhatItIs() throws {
        let one = #"{"b":"strip","look":"picks","pieces":[{"p":"pick","n":"1","head":"div.bed","tail":" · “North bed”","after":"Page element · example.com","press":"pick:0"}]}"#
        let drawn = try Self.drawn(#"[{"b":"w","i":"A pick:"},\#(one),{"b":"w","i":"and more."}]"#)
        #expect(drawn.bubble?.height == 10 + 22.75 + 56 + 22.75 + 10 && Self.near(drawn.plates(.chipFill).first, 16, 36.75, 240, 48, by: 0.01))
        #expect(Self.near(drawn.baselines(.strongInk), [57.75]) && Self.near(drawn.baselines(.softInk), [72.75]) && Self.near(drawn.lines.map(\.baseline), [26, 104.75]))
        #expect(drawn.controls.map(\.action) == ["press:pick:0"])
        let open = one.replacingOccurrences(of: #""press""#, with: #""open":true,"report":"Element: div.bed\nText: North bed","less":"Collapse","press""#)
        let opened = try Self.drawn("[" + open + "]")
        #expect(opened.plates(.chipFill).first?.height == 48 + 24 + 36 + 41 && opened.controls.map(\.label).last == "Collapse")
    }

    @Test func theNotesNumbersAreOverTheBubble() throws {
        let words = #"[{"b":"w","i":"Please apply my two notes, both of them."}]"#
        let drawn = try Self.drawn(words, over: #"[{"look":"files","pieces":[{"p":"notes","label":"Annotations 1–2"}]}]"#), chip = try #require(drawn.plates(.notesFill).first)
        #expect(chip.minY == -40 && chip.height == 32 && abs(chip.width - 142.484) < 0.6 && chip.maxX == drawn.bubble?.width)
        let label = try #require(drawn.words.map(\.y).min())
        #expect(abs(label + 19) < 0.01 && drawn.icons.first?.name == MacAgentPaneMarks.icon("agent.chat"))
    }

    // MARK: Long prompts

    static func long(_ lines: Int, open: Bool = false, with strip: String = "", _ line: (Int) -> String = { "Line \($0) of the plan" }) throws -> TranscriptItem {
        let words = String(decoding: try JSONEncoder().encode((1...lines).map(line).joined(separator: "\n")), as: UTF8.self)
        var item = try item(#"[{"b":"w","i":\#(words)}\#(strip)]"#)
        item.fold = RichFold(more: "Show more", less: "Show less", open: open)
        return item
    }

    @Test func aLongPromptShowsItsFirstLines() throws {
        let view = try Self.view(try Self.long(30)), drawn = Self.Drawn(view)
        #expect(drawn.next == Double(535))
        let band = try #require(ScrollBoxTests.box(view.surface.viewport.frame().blocks))
        #expect(band.bottom - band.top == 455 && band.fadeBottom == 22.75 && band.top == 42)
        // Its words draw at the bubble's foot, wherever the box ends.
        let more = try #require(drawn.controls.first)
        #expect(more.action == "toggle" && more.label == "Show more" && more.plate?.height == 24)
        // A wheel over it scrolls the transcript.
        let document = view.surface.document
        #expect(document.heights.boxes(at: 200, x: 700).isEmpty && !document.scrollBox("ask", by: 40))
        // Twenty lines are not folded, and an opened prompt has its row at its foot.
        #expect(Self.Drawn(try Self.view(try Self.long(20))).next == Double(507))
        let opened = Self.Drawn(try Self.view(try Self.long(30, open: true)))
        #expect(opened.bubble?.height == 730.5 && opened.next == 730.5 + 32 && Self.near(opened.baselines(.muted), [712.5]))
        #expect(opened.controls.first?.label == "Show less")
    }

    /// What it was sent with, in its bubble, is under the fold's row and shows whether it is open or not.
    @Test func aFoldEndsOverWhatIsUnderTheWords() throws {
        let strip = #",{"b":"strip","look":"images","pieces":[{"p":"pic","id":"a","w":100,"h":80}]}"#
        let folded = Self.Drawn(try Self.view(try Self.long(30, with: strip))), opened = Self.Drawn(try Self.view(try Self.long(30, open: true, with: strip)))
        #expect(Self.near([folded.next, opened.next], [589 + 32, 816.5 + 32], by: 0.01))
        #expect(folded.controls.map(\.label) == ["Show more"] && opened.controls.map(\.label) == ["Show less"])
        #expect(Self.near(folded.pictures.first?.frame, 16, 499, 100, 80, by: 0.01) && Self.near(opened.pictures.first?.frame, 16, 726.5, 100, 80, by: 0.01))
    }

    /// Whether it is long is the column's to say: words that wrap to more than twenty lines fold only where they do.
    @Test func aPromptFoldsByTheLinesItTakes() throws {
        let view = try Self.view(try Self.long(12) { _ in "Water the north bed before the sun is over the wall" })
        func folded() -> Bool { !view.surface.viewport.frame().blocks.flatMap(\.bands).isEmpty }
        #expect(!folded())
        view.setFrameSize(NSSize(width: 360, height: 1200))
        #expect(folded())
        view.setFrameSize(NSSize(width: 800, height: 1200))
        #expect(!folded())
    }

    /// Typed words are laid out in parts, and read and copied as one: every line in its place, every space its own.
    @Test func longTypedWordsAreOneText() throws {
        let words = (1...300).map { $0 % 7 == 0 ? "" : "Line  \($0) of   the plan" }.joined(separator: "\n")
        let json = String(decoding: try JSONEncoder().encode(words), as: UTF8.self), view = try Self.view(try Self.item(#"[{"b":"w","i":\#(json)}]"#))
        #expect(view.surface.document.itemRange(ofItem: 0).count > 2)
        #expect(Self.Drawn(view).bubble?.height == CGFloat(6_845))
        let copied = try RichCopyTests.copy(of: view, from: "Line  1 of", to: "Line  300 of   the plan")
        #expect(copied.plain == words)
    }

    /// A copy has the words, their spaces as typed, and nothing for a picture or a file.
    @Test func aCopyLeavesOutWhatIsNoWords() throws {
        let view = try Self.view(try Self.item(#"[{"b":"w","i":["Two  beds: ",\#(Self.picture("a", 100, 80)),"north,\n  south"]},{"b":"paste","label":"Pasted from Codex","t":"*Dig*"}]"#,
                                               over: #"[{"look":"files","pieces":[{"p":"file","icon":"doc","head":"notes.md"}]}]"#))
        #expect(try RichCopyTests.copy(of: view, from: "Two  beds", to: "*Dig*").plain == "Two  beds: north,\n  south\n*Dig*")
        #expect(try RichCopyTests.copy(of: view, from: "Two  beds", to: "south").html?.contains("white-space: pre-wrap") == true)
    }

    /// Copied with a call after it, what was typed ends in one line end, as the page's own copy ends it, however long it is.
    @Test func typedWordsEndInOneLineInAPagesCopy() throws {
        let words = (1...200).map { "Line \($0) of the plan" }.joined(separator: "\n"), json = String(decoding: try JSONEncoder().encode(words), as: UTF8.self)
        let call = TranscriptItem(id: "call", role: .assistant, kind: .tool, title: "Read beds.txt" + MacAgentPaneMarks.open, string: "north\nsouth")
        let host = try PaneHost(items: [try Self.item(#"[{"b":"w","i":\#(json)}]"#), call])
        #expect(host.document.itemRange(ofItem: 0).count > 1)
        #expect(try RichCopyTests.copy(of: host.view, from: "Line 1 of", to: "south").plain == words + "\nnorth\nsouth")
    }
}
#endif

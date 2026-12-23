#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A prompt the Chief sent for the person, as React draws it (ChiefPromptBubble.tsx): Metal drew none of it, so the turn it began had
/// no prompt over it.
@MainActor @Suite("A prompt the Chief sent")
struct ChiefPromptTests {
    private typealias Pieces = PromptPieceTests
    private typealias Boxes = ScrollBoxTests

    private static func prompt(_ words: String, from sender: PageSender, fold: RichFold? = nil) -> TranscriptItem {
        var item = TranscriptItem(id: "ask", role: .user, kind: .text, rich: PageReply([.typed(PageWords([PageSpan(words)]))]).prompt(under: [], from: sender))
        item.fold = fold
        return item
    }

    private static func context(_ lines: [String], open: Bool, date: String = "") -> TranscriptItem {
        let fields = ["context", "Context from the Chief (3 lines)", "Copy", date]
        let title = MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field) + (open ? MacAgentPaneMarks.open : "")
        return TranscriptItem(id: "call", role: .assistant, kind: .tool, title: title, string: open ? lines.joined(separator: "\n") : "")
    }

    /// Who sent it is 20 over the bubble, its words ending 4 before the bubble's edge, after a round picture or a disc of letters.
    @Test(arguments: [PageSender(label: "Sent from Scout", pic: "face"), PageSender(label: "Sent from Scout", text: "S"), PageSender(label: "Sent from Scout")])
    func itSaysWhoSentIt(sender: PageSender) throws {
        let drawn = Pieces.Drawn(try Pieces.view(Self.prompt("Rake the leaves.", from: sender))), bubble = try #require(drawn.bubble)
        let words = drawn.words.filter { $0.ink == MacColor.muted.index && $0.y < 0 }, first = try #require(words.map(\.x).min())
        #expect(Double(bubble.minY) == 32 + 20 && Double(bubble.maxX) == 784)
        let left = Double(bubble.width) - 4 - Double(MacAgentPanePresenter.lineWidth("Sent from Scout", MacAgentPanePresenter().caption))
        let disc = CGRect(x: left - 18, y: -18, width: 14, height: 14)
        if sender.pic != nil {
            let picture = try #require(drawn.pictures.first)
            #expect(Pieces.near(picture.frame, disc.minX, disc.minY, 14, 14) && picture.radius == 7 && picture.fills && picture.src == RichPicture.sent("face"))
        } else {
            #expect(drawn.pictures.isEmpty && drawn.plates(.card).count == (sender.text == nil ? 0 : 1))
            if sender.text != nil { #expect(Pieces.near(drawn.plates(.card).first, disc.minX, disc.minY, 14, 14)) }
        }
        #expect(abs((sender.text == nil ? first : words.map(\.x).filter { $0 >= left - 1 }.min() ?? 0) - left) < 1)
    }

    /// VoiceOver hears it before the prompt.
    @Test func voiceOverSaysWhoSentIt() {
        #expect(MacAgentPanePresenter().accessibilityKind(Self.prompt("Rake.", from: PageSender(label: "Sent from Scout"))) == "Sent from Scout. ")
    }

    /// A long one shows six lines over Show more, where a person's shows twenty.
    @Test func aLongOneShowsSixLines() throws {
        func view(open: Bool) throws -> MetalTranscriptNSView {
            let words = (1...12).map { "Bed \($0)" }.joined(separator: "\n"), fold = RichFold(more: "Show more", less: "Show less", open: open, cut: !open, lines: 6)
            return try Pieces.view(Self.prompt(words, from: PageSender(label: "Sent from Scout"), fold: fold))
        }
        let folded = try view(open: false), band = try #require(Boxes.box(folded.surface.viewport.frame().blocks))
        #expect(band.bottom - band.top == 136.5 && band.fadeBottom == 22.75 && band.top == 32 + 20 + 10)
        // Its words, the bubble's padding and the row at its foot.
        let whole = Pieces.Drawn(try view(open: true))
        #expect(Pieces.Drawn(folded).bubble?.height == 136.5 + 20 + 28 && whole.bubble?.height == 12 * 22.75 + 20 + 28)
    }

    // MARK: What it came with

    /// What the row draws, from its line's right end and top: the column's is at 784, 754 wide.
    private struct Shown {
        var line = CGRect.zero, icons: [PlacedIcon] = [], words: [CGPoint] = [], plate: CGRect?, controls: [PlacedControl] = []

        @MainActor init(_ item: TranscriptItem) throws {
            let document = try Boxes.view(item).surface.document
            let blocks = document.itemRange(ofItem: 1).map { (laid: document.laidBlock($0).block, top: CGFloat(document.top(of: $0))) }
            let head = try #require(blocks.first), opens = try #require(head.laid.controls.first)
            line = opens.rect.offsetBy(dx: 0, dy: head.top)
            let dx = -CGFloat(784), dy = -line.minY
            for (laid, top) in blocks {
                icons += laid.icons.map { var icon = $0; icon.rect = icon.rect.offsetBy(dx: dx, dy: top + dy); return icon }
                words += document.inked(laid.glyphs).map { CGPoint(x: CGFloat($0.x) + dx, y: CGFloat($0.y) + top + dy) }
                controls += laid.controls.map { var control = $0; control.rect = control.rect.offsetBy(dx: dx, dy: top + dy); return control }
                for rect in laid.rects where rect.color == MacColor.contextFill.index {
                    let part = rect.rect.offsetBy(dx: dx, dy: top + dy)
                    plate = plate?.union(part) ?? part
                }
            }
        }
    }

    private static let label = Double(MacAgentPanePresenter.lineWidth("Context from the Chief (3 lines)", MacAgentPanePresenter().caption))
    private static let advance = Double(MacAgentPanePresenter.lineWidth("x", MacAgentPanePresenter.mono(12)))

    /// Closed it is a line 20 tall at the bubble's right: a chevron, its words, and 6 after them the button that copies it all.
    @Test func whatItCameWithIsALine() throws {
        let shown = try Shown(Self.context([], open: false)), from = -26 - Self.label
        #expect(shown.line.maxX == 784 && shown.line.height == 20 && shown.plate == nil)
        #expect(Pieces.near(shown.icons.first?.rect, from - 16, 4, 12, 12) && Pieces.near(shown.icons.last?.rect, -18, 2, 16, 16))
        #expect(abs(Double(shown.words.map(\.x).min() ?? 0) - from) < 1)
        let copy = try #require(shown.controls.last)
        #expect(Pieces.near(copy.rect, -20, 0, 20, 20) && copy.label == "Copy")
    }

    /// Open, the text is 4 under it on a plate as wide as its widest line, at least as wide as the line and at most 70 % of the column,
    /// whose ends are 8 over and under its words. It is in the browser's own fixed font, whatever the pane's code is in.
    @Test(arguments: [(length: 3, width: 0.0), (length: 50, width: 50), (length: 200, width: -1)])
    func openedItShowsItsText(length: Int, width: Double) throws {
        let shown = try Shown(Self.context(["a", String(repeating: "x", count: length), "b"], open: true)), plate = try #require(shown.plate)
        let wide = width < 0 ? 754 * 0.7 : width == 0 ? Self.label + 42 : width * Self.advance + 24
        let rows = width < 0 ? 2 + (Double(length) * Self.advance / (754 * 0.7 - 24)).rounded(.up) : 3
        #expect(Pieces.near(plate, -wide, 24, wide, rows * 18 + 16, by: 1))
        let first = try #require(shown.words.filter { $0.y > 24 }.map(\.x).min())
        #expect(abs(Double(first) - (12 - wide)) < 1)
    }

    /// It is 320 tall at most, and scrolls in itself from there.
    @Test func aLongOneScrolls() throws {
        let short = try Boxes.view(Self.context(Array(repeating: "x", count: 3), open: true)), long = try Boxes.view(Self.context(Array(repeating: "x", count: 40), open: true))
        #expect(Boxes.shown(short).band == nil && Boxes.shown(long).band != nil)
        #expect(Boxes.callHeight(long) - Boxes.callHeight(short) == 320 - (3 * 18 + 16))
    }

    /// The day it was sent on stands over it, as it does over a prompt.
    @Test func theDayStandsOverIt() throws {
        let plain = try Shown(Self.context([], open: false)), dated = try Shown(Self.context([], open: false, date: "Today at 9:12"))
        #expect(plain.words.allSatisfy { $0.y > 0 } && dated.words.filter { $0.y < 0 }.count == "Todayat9:12".count)
    }
}
#endif

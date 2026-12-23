#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// What stands on a row beside its words, as measured in React's page beside 65217beb.
@MainActor @Suite("The pane's rows")
struct PaneRowTests {
    typealias Line = PageLineTests

    private static func block(_ item: TranscriptItem, now: Double = 0) throws -> LaidBlock { try laid(item, now: now).block }

    /// The row, and what its glyphs draw.
    private static func laid(_ item: TranscriptItem, now: Double = 0) throws -> (block: LaidBlock, inked: [PlacedGlyph]) {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 400))
        view.surface.document.clock = { now }
        view.setItems([item])
        let block = view.surface.document.laidBlock(0).block
        return (block, view.surface.document.inked(block.glyphs))
    }

    /// How long a call has run stands at its row's end in room for the widest time of its shape, so a tick moves nothing.
    @Test func aRunningCallsTimeStandsAtItsRowsEnd() throws {
        func time(_ seconds: Double) throws -> [PlacedGlyph] {
            let item = Line.line("t", "Ran oak") { $0.clock = .init(before: "", after: "", base: 1000) }
            return try Self.laid(item, now: 1000 + seconds * 1000).inked.filter { $0.color == MacColor.muted.index }
        }
        let nine = try time(9), ten = try time(10), minute = try time(75)
        try #require(nine.count == 2 && ten.count == 3 && minute.count == 5)
        #expect(nine[0].x == ten[0].x && nine[0].y == ten[0].y)
        #expect(minute[0].x < ten[0].x && ten[2].x > 770 && ten[2].x < 784)
    }

    /// The lines an edit added and removed come 8 after its words and 4 apart, then "failed", then the chevron: 12 px, 1.8 after them.
    @Test func countsStandBeforeFailedAndTheChevron() throws {
        let item = Line.line("e", "Edited oak") { ($0.counts, $0.word) = (["+12", "-3"], "failed") }
        let (block, inked) = try Self.laid(item)
        func run(_ color: MacColor) throws -> (from: CGFloat, count: Int) {
            let glyphs = inked.filter { $0.color == color.index }
            let first = try #require(glyphs.first)
            return (CGFloat(first.x), glyphs.count)
        }
        let added = try run(.diffAddCount), removed = try run(.diffDeleteCount), failed = try run(.failure)
        let row = MacAgentPanePresenter.system(13, bold: false), figures = MacAgentPanePresenter.tabular(13, bold: false)
        func width(_ words: String, _ font: CTFont) -> CGFloat { MacAgentPanePresenter.lineWidth(words, font) }
        let words = 24 + width("Edited oak", row), first = try #require(block.lines.first)
        let start = first.origin.x - 24
        #expect(abs(added.from - start - words - 8) < 0.1, "\(added.from - start - words)")
        #expect(abs(removed.from - added.from - width("+12", figures) - 4) < 0.1)
        #expect(abs(failed.from - removed.from - width("-3", figures) - 3.9) < 0.1)
        let chevron = try #require(block.icons.last)
        #expect(chevron.rect.width == 12 && chevron.rect.midY == block.icons[0].rect.midY)
        #expect(abs(chevron.rect.minX - failed.from - width("failed", row) - 1.8125) < 0.1, "\(chevron.rect.minX)")
    }

    /// An opened call's command wears the colours its item has for it, over all its lines; what is past them is plain.
    @Test func aCommandWearsItsItemsColours() throws {
        let command = "for b in 1 2\ndo seq \u{E9}\"$b\"; done"
        var item = Line.line("c", "Ran a loop", open: true) { $0.command = command }
        // `for` a keyword; `seq`, on the next line, a function; then a constant past a letter of two bytes.
        item.ink = CodeInk([5, 3, 6, 13, 0, 3, 5, 2, 0, 4, 4], lines: [0..<command.utf8.count], of: Array(command.utf8))
        let glyphs = try Self.block(item).glyphs
        func count(_ color: MacColor) -> Int { glyphs.filter { $0.color == color.index }.count }
        #expect(count(.keyword) == 3 && count(.function) == 3 && count(.constant) == 4)
        #expect(MacAgentPanePresenter.shellInk(command, item.ink).map(\.0).joined() == command)
    }

    private static func card(_ id: String, _ fields: [String]) -> TranscriptItem {
        TranscriptItem(id: id, role: .assistant, kind: .tool, title: MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field), text: [])
    }

    /// A turn's buttons are squares side by side, the first one's glyph on the column's edge, a retry's menu a narrow one after it.
    @Test func aTurnsButtonsStandSideBySide() throws {
        let block = try Self.block(Self.card("f", ["footer", "pad", "copy=action.copy=Copy", "retry=action.retry=Retry", "retry-model=disclosure.expanded=Models"]))
        let left = block.controls[0].rect.minX + 4
        #expect(block.controls.map { $0.rect.minX - left } == [-4, 20, 44] && block.controls.map(\.rect.width) == [24, 24, 16])
        #expect(block.icons.map { $0.rect.minX - left } == [0, 24, 44] && block.icons.map(\.rect.width) == [16, 16, 12])
        #expect(Set(block.icons.map(\.rect.midY)).count == 1 && block.icons.allSatisfy { !$0.revealsOnHover })
    }

    /// What became of a retry follows the card's buttons.
    @Test func whatARetryCameToFollowsTheButtons() throws {
        let (block, inked) = try Self.laid(Self.card("e", ["error", "Busy.", "again=Try again=1", "529", "", "", "Failed again"]))
        let button = try #require(block.controls.first { $0.action == "again" }).rect
        let note = try #require(inked.first { $0.color == MacColor.muted.index })
        let at = CGPoint(x: CGFloat(note.x) - button.maxX, y: CGFloat(note.y))
        #expect(at.x >= 7.9 && at.x < 10)
        #expect(at.y > button.minY && at.y < button.maxY)
    }

    /// Pointing at any row of a turn shows that turn's buttons, not another's, and pointing at a prompt shows its own.
    @Test func pointingAtATurnShowsItsButtons() throws {
        func text(_ id: String, _ role: TranscriptItem.Role) -> TranscriptItem { TranscriptItem(id: id, role: role, kind: .text, string: id) }
        let view = try Line.view([text("oak", .user), text("ash", .assistant), Self.card("f1", ["footer-rest", "pad", "copy=action.copy=Copy"]),
                                  text("elm", .user), text("yew", .assistant), Self.card("f2", ["footer-rest", "pad", "copy=action.copy=Copy"])])
        let surface = view.surface, document = surface.document
        var now = 0.0
        func shown(_ item: Int) -> Range<Int>? {
            let block = document.firstBlock(ofItem: item), laid = document.laidBlock(block).block
            surface.hover(at: nil, now: now)
            now += 1
            surface.hover(at: CGPoint(x: 400, y: document.top(of: block) + Double(laid.height) - 2 - surface.viewport.offset), now: now)
            now += 1
            return OfferTests.rows(surface, now).first?.blocks
        }
        let first = document.itemRange(ofItem: 2), second = document.itemRange(ofItem: 5)
        #expect(shown(1) == first && shown(2) == first && shown(4) == second)
        #expect(shown(0) == document.itemRange(ofItem: 0) && shown(3) == document.itemRange(ofItem: 3))
        // And they draw only then.
        func icons() -> Int {
            surface.renderer.build(surface.viewport.frame().blocks, document: document, overlay: .init(rows: OfferTests.rows(surface, now)), scale: 1, width: 800)
            return surface.renderer.instances.filter { $0.kind & 0xFF == 4 }.count
        }
        surface.hover(at: nil, now: now)
        now += 1
        let rest = icons()
        _ = shown(1)
        #expect(rest == 0 && icons() == 1)
    }
}
#endif

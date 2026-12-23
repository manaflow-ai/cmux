import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CoreText
import Foundation
import Testing

/// The Metal transcript's `Edited` card in a narrow pane (a split), at the record boundary: React's cardFit.css on
/// the card's own width. Text never runs under a button; a cut title or path ends in an ellipsis.
@Suite("Metal transcript narrow pane")
struct AgentPaneMetalNarrowTests {
    static let longPath = "src/renderer/transcript_layout_engine_widths.rs"

    static func laid(_ card: TranscriptItem, width: CGFloat) -> [LaidBlock] {
        let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
        document.setItems([card])
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    static func card(opened: Bool = false) throws -> TranscriptItem {
        let records = AgentPaneMetalEditCardTests.editedTurn(opened: opened ? ["edit-cedit-1"] : [], path: longPath)
        return try #require(records.items.first { $0.id == "edit-cedit-1" })
    }

    /// At 214 (the chat beside a Changes split: a 174.5 px card) the title is cut and Undo is its glyph alone under it;
    /// at 330 Undo, labelled, moves under the title; at 420 and 700 they share the line (the title cut at 420, whole
    /// at 700). The title always ends before Undo and the chevron (verify on 7ca739a: the title ran under Undo once a
    /// split narrowed the pane).
    @Test(arguments: [214.0, 330.0, 420.0, 700.0])
    func theTitleNeverRunsUnderTheButtons(width: Double) throws {
        let head = try #require(Self.laid(try Self.card(), width: width).first)
        let title = try #require(head.lines.first)
        let titleRight = title.origin.x + CGFloat(CTLineGetTypographicBounds(title.line, nil, nil, nil))
        let undo = try #require(head.controls.first { $0.action == "undo" })
        let toggle = try #require(head.controls.first { $0.action == "toggle" }?.lit)
        #expect(titleRight <= toggle.minX - 6)
        // Under 297.5 of content the row reaches 8 past the column (`--cv-lead-outset`).
        let cardWidth = width - (width - 32 < 297.5 ? 22 : 30) - 16
        if cardWidth >= 360 {
            #expect(undo.rect.minY < title.bottom && titleRight <= undo.rect.minX)
        } else {
            #expect(undo.rect.minY >= title.bottom + 20)
            #expect(abs(undo.rect.minX + 6 - (title.origin.x + 8)) < 0.5)
        }
        // Under 260 the button keeps its name but draws only its glyph: no label glyphs inside it.
        let labelGlyphs = head.glyphs.filter { undo.rect.contains(CGPoint(x: CGFloat($0.x) + 1, y: CGFloat($0.y) - 4)) }
        #expect(labelGlyphs.isEmpty == (cardWidth < 260))
        #expect(undo.label == "Undo")
        let whole = "Edited " + (Self.longPath as NSString).lastPathComponent
        #expect(width >= 700 ? head.text == whole : head.text.hasSuffix("\u{2026}") && head.text.count < whole.count)
    }

    /// Opened in a narrow pane, the file row's path is cut with an ellipsis before its counts and buttons; the row's
    /// control still names the whole path.
    @Test func aCutPathEndsInAnEllipsis() throws {
        let head = try #require(Self.laid(try Self.card(opened: true), width: 330).first)
        let row = try #require(head.controls.first { $0.action == "toggle-file" })
        #expect(row.label.hasPrefix(Self.longPath))
        let wrap = try #require(head.controls.first { $0.action == "wrap-diff" })
        let pathEnd = row.rect.maxX - 4
        #expect(pathEnd < wrap.rect.minX - 8)
        let font = NSFont.systemFont(ofSize: 13) as CTFont
        var ellipsis: CGGlyph = 0
        var character: UniChar = 0x2026
        #expect(CTFontGetGlyphsForCharacters(font, &character, &ellipsis, 1))
        let pathGlyphs = head.glyphs.filter { abs(CGFloat($0.y) - (row.rect.midY + 4)) < 6 && CGFloat($0.x) < pathEnd }
        #expect(pathGlyphs.count < Self.longPath.count)
        #expect(pathGlyphs.max { $0.x < $1.x }?.glyph == ellipsis)
    }

    /// A failed turn's card, swept across narrow panes, lays out as React's TurnFailure: the cause wraps clear of the ×
    /// (the card's 12 padding and the cause's padding-inline-end 24 + 8), and the buttons wrap as flex-wrap does, on
    /// their exact widths (words + 8 + 8 padding + 1 + 1 border, gap 8). Verify 627660d r-narrow-failcard at a 248 px
    /// card: React wrapped the cause on 3 lines and kept Sign in again beside Use an API key; Metal wrapped it on 2 and
    /// gave every button a row, its widths rounded up.
    @Test func aFailedTurnsCardWrapsAsReactsInANarrowPane() throws {
        let records = AgentPaneMetalFailureTests.failedTurn(harness: "claude", logins: ["claude"], durationMs: 1900)
        let item = try #require(records.items.first { $0.id.hasPrefix("failure-") })
        let caption = NSFont.systemFont(ofSize: 12) as CTFont
        func width(_ label: String) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label,
                                                                           attributes: [.font: caption]))
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + 18
        }
        var checked = 0
        for width2x in 520...720 {
            let paneWidth = Double(width2x) / 2
            let card = try #require(Self.laid(item, width: paneWidth).first { $0.controls.contains { $0.action == "dismiss" } })
            let ring = try #require(card.rects.first).rect
            let textLeft = ring.minX + 36, rowEnd = ring.maxX - 12
            let buttons = card.controls.filter { $0.action != "dismiss" && $0.action != "toggle" }
            #expect(buttons.map(\.label) == ["Sign in again", "Use an API key", "Retry", "Switch model"])
            // flex-wrap: an item goes to the next line when it would overflow this one.
            var x = textLeft, row = 0, rows: [Int] = [], close = false
            for button in buttons {
                let w = width(button.label)
                if abs(x + w - rowEnd) < 0.05 { close = true }
                if x + w > rowEnd, x > textLeft { x = textLeft; row += 1 }
                rows.append(row)
                x += w + 8
            }
            let tops = Array(Set(buttons.map(\.rect.minY))).sorted()
            let laidRows = buttons.compactMap { button in tops.firstIndex(of: button.rect.minY) }
            if !close {
                #expect(laidRows == rows, "pane \(paneWidth): rows \(laidRows), React's \(rows)")
                checked += 1
            }
            // The cause's words start clear of the ×'s room.
            let firstButton = try #require(buttons.first).rect.minY
            let cause = card.glyphs.filter { CGFloat($0.y) < firstButton && CGFloat($0.x) > textLeft - 1 }
            let causeEnd = try #require(cause.map { CGFloat($0.x) }.max())
            #expect(causeEnd < ring.maxX - 12 - 32, "pane \(paneWidth): a cause glyph at \(causeEnd)")
        }
        #expect(checked > 150)
    }
}

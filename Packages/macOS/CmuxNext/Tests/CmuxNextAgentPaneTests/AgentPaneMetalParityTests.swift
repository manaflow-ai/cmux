import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CoreText
import Foundation
import Testing

/// The Metal side against React's CSS, at the presenter boundary (verify on ea00197: Undo bolder, the edit icon
/// smaller, Rust type names plain, the image chip's corners smaller, Shell Wrap lines never shown, an unwrapped Shell
/// line clipped with no fade, the column about 10 pt narrower in a narrow half).
@Suite("Metal transcript parity with React")
struct AgentPaneMetalParityTests {
    static func document(_ items: [TranscriptItem], width: CGFloat = 700) -> TranscriptDocument {
        let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
        document.setItems(items)
        return document
    }

    static func laid(_ items: [TranscriptItem], width: CGFloat = 700) -> [LaidBlock] {
        let document = Self.document(items, width: width)
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    /// A capitalized Rust name takes the type colour, as the grammar's `entity.name.type.rust`; a path's namespace
    /// (`Vec::new`) stays plain.
    @Test func rustTypeNamesTakeTheTypeColour() throws {
        let reply = "```rust\nfn main() {}\nu32\nlet shelves: Vec<Shelf> = Vec::new();\n```\n"
        let blocks = Self.laid([TranscriptItem(id: "a1", role: .assistant, kind: .text, string: reply)])
        let primitive = try #require(blocks.first { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == "u32" })
        let type = try #require(primitive.glyphs.first).color
        #expect(primitive.glyphs.allSatisfy { $0.color == type })
        let line = try #require(blocks.first { $0.text.contains("Vec<Shelf>") })
        #expect(line.glyphs.filter { $0.color == type }.count == 8) // `Vec` and `Shelf`, not `Vec::new`'s `Vec`
    }

    /// Undo reads at the card's regular weight (`font: inherit`), as its title; the file glyph is 24 px.
    @Test func undoIsRegularAndTheEditIconIs24() throws {
        let records = AgentPaneMetalEditCardTests.editedTurn()
        let card = try #require(records.items.first { $0.id == "edit-cedit-1" })
        let head = try #require(Self.laid([card]).first)
        let undo = try #require(head.controls.first { $0.action == "undo" })
        let label = head.glyphs.filter { undo.rect.contains(CGPoint(x: CGFloat($0.x) + 1, y: CGFloat($0.y) - 4)) }
        let title = try #require(head.glyphs.first)
        #expect(!label.isEmpty && label.allSatisfy { $0.font == title.font })
        let icon = try #require(head.icons.first { $0.name == MacAgentPaneMarks.icon("diff.file") })
        #expect(icon.rect.size == CGSize(width: 24, height: 24))
    }

    /// A tool call's picture chip has the loaded picture's corners (`--cv-media-radius` 8) and its 1 px outline over
    /// it, the text at 12%, on the picture's own pixels (verify on 558bb23: Metal's ring under the picture drew the chip
    /// a pixel larger, rounder and higher, with no line). 2 over the row's line, as React's sits 6 over the name's ink.
    @Test func theChipPictureHasThePicturesCorners() throws {
        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]
        png += [0, 0, 1, 0x40, 0, 0, 0, 0xC8]
        let call: [String: Any] = [
            "kind": "read", "status": "completed", "title": "Read shot.png", "locations": [["path": "/tmp/shot.png"]],
            "content": [["type": "content", "content": ["type": "image", "data": Data(png).base64EncodedString()]]],
        ]
        let row = try #require(Self.laid([AgentPaneMetalRecords.toolItem(call, id: "cshot")]).first)
        let frame = try #require(row.imageFrame)
        #expect(row.imageRadius == 8)
        #expect(row.imageOutline != TranscriptPalette.clear)
        #expect(!row.rects.contains { $0.rect == frame })
        let line = try #require(row.lines.first)
        #expect(frame.minY == line.top - 2)
        let presenter = MacAgentPanePresenter()
        #expect(presenter.palette(dark: false).colors[Int(row.imageOutline)] == RGBA(0, 0, 0, 0.12))
        #expect(presenter.palette(dark: true).colors[Int(row.imageOutline)] == RGBA(1, 1, 1, 0.12))
    }

    /// Wrap lines draws only while the pointer is over its Shell card: not on the row over it, nor on another item.
    @Test func shellWrapLinesShowsOnHover() throws {
        let records = AgentPaneMetalShellTests.shellTurn(output: "Compiling cmux\nFinished", opened: ["crun-1"])
        let shell = try #require(records.items.first { $0.id == "crun-1" })
        let reply = TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "Running the tests.\n")
        let document = Self.document([reply, shell])
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(600)
        let visible = viewport.frame().blocks
        let prose = try #require(visible.first), card = try #require(visible.first { document.blocks[$0.index].item == 1 })
        let wrap = try #require(card.block.icons.first { $0.name == MacAgentPaneMarks.icon("text.wrap") })
        let button = CGPoint(x: wrap.rect.midX, y: card.y + wrap.rect.midY)
        #expect(viewport.item(at: button) == 1 && viewport.card(at: button)?.contains(card.index) == true)
        let head = try #require(card.block.lines.first), line = CGPoint(x: 300, y: CGFloat(card.y) + head.origin.y - 4)
        #expect(viewport.item(at: line) == 1 && viewport.card(at: line) == nil)
        // The room over it is neither row's.
        #expect(viewport.item(at: CGPoint(x: 300, y: card.y + 4)) == nil)
        #expect(viewport.card(at: CGPoint(x: 300, y: prose.y + 4)) == nil)
        #expect(wrap.isDrawn(hovered: true) && !wrap.isDrawn(hovered: false))
    }

    /// Unwrapped, Shell lines wider than the card scroll sideways together between its paddings, fading over their last
    /// 32 px while more lies past them, and the card is a scrollbar's lane (8) taller; wrapped, neither (measured off
    /// the React pane on c6a88ce).
    @Test func unwrappedShellLinesScrollTogetherAndFade() throws {
        let long = String(repeating: "warning: unused variable in the transcript layout ", count: 12)
        var records = AgentPaneMetalShellTests.shellTurn(output: long + "\ndone", opened: ["crun-1"])
        let shell = try #require(records.items.first { $0.id == "crun-1" })
        let wrapped = try #require(Self.laid([shell]).last)
        #expect(wrapped.sideways == nil && wrapped.height == 18 + 12 + 8)
        _ = records.toggle("wrap:crun-1")
        let document = Self.document([try #require(records.items.first { $0.id == "crun-1" })])
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(600)
        let lines = viewport.frame().blocks.suffix(2)
        #expect(try #require(lines.last).block.height == CGFloat(46))
        for line in lines {
            #expect(line.block.sideways?.rect.minX == 30 + 12 && line.block.sideways?.rect.maxX == 700 - 16 - 12)
            #expect(line.sideways?.right == 32 && line.sideways?.left == 0 && line.sideways?.evenly == true)
        }
        // A swipe over the short last line moves both, to the long one's end, where nothing fades.
        let last = try #require(lines.last), at = CGPoint(x: 300, y: last.y + 9)
        let hit = try #require(viewport.sidewaysBox(at: at))
        viewport.sideways.scroll(hit.key, hit.box, by: 100_000)
        let ends = viewport.frame().blocks.suffix(2).compactMap(\.sideways)
        #expect(ends.count == 2 && ends[0].offset == ends[1].offset && ends[0].offset == hit.box.reach && ends[0].offset > 1000)
        #expect(ends.allSatisfy { $0.right == 0 })
    }

    /// A wrapped Shell line hangs under its start (`.cv-line`: `padding-inline-start: 2ch; text-indent: -2ch`): its
    /// next rows start two `0`s in (verify on ea00197: Metal's continuation rows had no indent).
    @Test func aWrappedShellLineHangs() throws {
        let long = String(repeating: "warning: unused variable in the transcript layout ", count: 12)
        let records = AgentPaneMetalShellTests.shellTurn(output: long, opened: ["crun-1"])
        let blocks = Self.laid([try #require(records.items.first { $0.id == "crun-1" })])
        let lines = try #require(blocks.dropFirst().first).lines
        #expect(lines.count > 2)
        let ch = CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(
            string: "00", attributes: [.font: try #require(NSFont(name: "Menlo", size: 12))])), nil, nil, nil))
        #expect(abs(lines[1].origin.x - lines[0].origin.x - ch) < 0.5)
        #expect(lines.dropFirst().allSatisfy { $0.origin.x == lines[1].origin.x })
    }

    /// A Shell flag is an attribute (shellHighlight.ts, ANSI slot 3: the constants' yellow), not a keyword's pink.
    @Test func aShellFlagIsYellow() throws {
        let update: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "run-1", "kind": "execute", "status": "completed",
            "rawInput": ["command": "grep -e x | head"],
            "content": [["type": "content", "content": ["type": "text", "text": "x"]]],
        ]
        var records = AgentPaneMetalRecords(opened: ["crun-1"])
        _ = records.take(["seq": 3, "dir": "agent", "kind": "session_update", "msg": ["params": ["update": update]]])
        let shell = try #require(records.items.first { $0.id == "crun-1" })
        let head = try #require(Self.laid([shell]).first)
        let constant = try #require(Self.laid([TranscriptItem(id: "a1", role: .assistant, kind: .text,
                                                              string: "```rust\ntrue\n```\n")])
            .first { $0.text.contains("true") }?.glyphs.first).color
        // The command's line: `$ grep -e x | head`, one glyph a character.
        let command = head.glyphs.filter { abs($0.y - (head.glyphs.last?.y ?? 0)) < 1 }.sorted { $0.x < $1.x }
        #expect(command.count == 18)
        #expect(command[7].color == constant && command[8].color == constant) // `-e`
        #expect(command[12].color != constant) // `|`, an operator: a keyword
    }

    /// The row's left edge: inset + lead, reaching 8 further out under 297.5 of content (`--cv-lead-outset`): a 327
    /// half starts its rows at 22, as React's, a 428 one at 30.
    @Test(arguments: [(327.0, 22.0), (428.0, 30.0), (900.0, 64.0)])
    func theColumnFollowsReactsInsets(width: Double, left: Double) throws {
        let blocks = Self.laid([TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "Shelf.\n")], width: width)
        let start = try #require(blocks.first?.glyphs.map(\.x).min())
        #expect(abs(Double(start) - left) < 0.5)
    }
}

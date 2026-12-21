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
    /// it, the text at 12%, on the picture's own pixels; 6 under the row's top (verify on 558bb23: Metal's ring under the
    /// picture drew a pixel larger and rounder with no line, and the chip sat 2 px higher).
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
        // The row's line sits 6 under its top too: the chip's top is the line's.
        let line = try #require(row.lines.first)
        #expect(frame.minY == line.top)
        let presenter = MacAgentPanePresenter()
        #expect(presenter.palette(dark: false).colors[Int(row.imageOutline)] == RGBA(0, 0, 0, 0.12))
        #expect(presenter.palette(dark: true).colors[Int(row.imageOutline)] == RGBA(1, 1, 1, 0.12))
    }

    /// Wrap lines draws only while the pointer is over its Shell card: the viewport names the item under the pointer
    /// and the icon draws on that item alone.
    @Test func shellWrapLinesShowsOnHover() throws {
        let records = AgentPaneMetalShellTests.shellTurn(output: "Compiling cmux\nFinished", opened: ["crun-1"])
        let shell = try #require(records.items.first { $0.id == "crun-1" })
        let prose = TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "Running the tests.\n")
        let document = Self.document([prose, shell])
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(600)
        let visible = viewport.frame().blocks
        func point(onItem item: Int) throws -> CGPoint {
            let block = try #require(visible.first { document.blocks[$0.index].item == item })
            return CGPoint(x: 300, y: block.y + 4)
        }
        let card = try #require(visible.first { document.blocks[$0.index].item == 1 })
        let wrap = try #require(card.block.icons.first { $0.name == MacAgentPaneMarks.icon("text.wrap") })
        #expect(viewport.item(at: try point(onItem: 1)) == 1)
        #expect(wrap.isDrawn(item: 1, hovered: viewport.item(at: try point(onItem: 1))))
        #expect(!wrap.isDrawn(item: 1, hovered: viewport.item(at: try point(onItem: 0))))
        #expect(!wrap.isDrawn(item: 1, hovered: nil))
    }

    /// Unwrapped, a Shell line wider than the card stops at the padding and fades over its last 32 px.
    @Test func anUnwrappedShellLineFadesAtTheEdge() throws {
        let long = String(repeating: "warning: unused variable in the transcript layout ", count: 12)
        var records = AgentPaneMetalShellTests.shellTurn(output: long, opened: ["crun-1"])
        _ = records.toggle("wrap:crun-1")
        let blocks = Self.laid([try #require(records.items.first { $0.id == "crun-1" })])
        let line = try #require(blocks.dropFirst().first)
        let edge: Float = 700 - 17.5 - 12
        let glyphs = line.glyphs.sorted { $0.x < $1.x }
        #expect(glyphs.allSatisfy { $0.x < edge - 2 })
        let ink = try #require(glyphs.first).color
        let fading = glyphs.filter { $0.x > edge - 32 }
        #expect(!fading.isEmpty && fading.allSatisfy { $0.color != ink })
        #expect(Set(fading.map(\.color)).count >= 3)
        #expect(glyphs.filter { $0.x < edge - 40 }.allSatisfy { $0.color == ink })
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
            string: "00", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)])), nil, nil, nil))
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
    @Test(arguments: [(327.0, 22.0), (428.0, 30.0), (900.0, 62.5)])
    func theColumnFollowsReactsInsets(width: Double, left: Double) throws {
        let blocks = Self.laid([TranscriptItem(id: "a1", role: .assistant, kind: .text, string: "Shelf.\n")], width: width)
        let start = try #require(blocks.first?.glyphs.map(\.x).min())
        #expect(abs(Double(start) - left) < 0.5)
    }
}

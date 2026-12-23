import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The Metal side's tool rows at the record and presenter boundary: the Shell card's Wrap lines and the image chip
/// (verify 9fd0e4ac: React's Shell card has Wrap lines, Metal's did not; Metal's chip picture was 32 x 22, React's
/// covers the 34 x 24 chip).
@Suite("Metal transcript shell and chip")
struct AgentPaneMetalShellTests {
    static func shellTurn(output: String, opened: Set<String>) -> AgentPaneMetalRecords {
        let update: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "run-1", "kind": "execute", "status": "completed",
            "rawInput": ["command": "cargo test"], "content": [["type": "content", "content": ["type": "text", "text": output]]],
        ]
        var records = AgentPaneMetalRecords(opened: opened)
        _ = records.take(["seq": 3, "dir": "agent", "kind": "session_update", "msg": ["params": ["update": update]]])
        return records
    }

    static func laid(_ item: TranscriptItem) -> [LaidBlock] {
        let document = TranscriptDocument(metrics: .mac, width: 700, presenter: MacAgentPanePresenter())
        document.setItems([item])
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    /// Wrap lines sits on the opened card beside Copy, its glyph drawn on hover; prose output wraps, and Wrap lines flips it (kept across a
    /// rebuild of the chat's records).
    @Test func wrapLinesFlipsTheShellOutput() throws {
        let long = String(repeating: "warning: unused variable in the transcript layout ", count: 12)
        var records = Self.shellTurn(output: long, opened: ["crun-1"])
        func outputLines() throws -> Int {
            let blocks = Self.laid(try #require(records.items.first { $0.id == "crun-1" }))
            #expect(blocks.first?.controls.contains { $0.action == "wrap" && $0.label == "Wrap lines" } == true)
            // Drawn only while the card is hovered (`.cv-shell:hover .cv-shell__wrap`).
            #expect(blocks.first?.icons.first { $0.name == MacAgentPaneMarks.icon("text.wrap") }?.revealsOnHover == true)
            return try #require(blocks.dropFirst().first).lines.count
        }
        #expect(try outputLines() > 1)
        #expect(records.toggle("wrap:crun-1").count == 1)
        #expect(try outputLines() == 1)
        let rebuilt = Self.shellTurn(output: long, opened: records.opened)
        let title = try #require(rebuilt.items.first { $0.id == "crun-1" }).title
        #expect(MacAgentPaneMarks.isOpenTitle(title) && title.hasPrefix("Run `cargo test`"))
        #expect(title == MacAgentPaneMarks.shellTitle(title, flipped: true, table: false))
        // Its row still reads the pane's words, not the flag.
        let rebuiltItem = try #require(rebuilt.items.first { $0.id == "crun-1" })
        let row = try #require(Self.laid(rebuiltItem).first)
        #expect(!row.text.contains(MacAgentPaneMarks.field))
    }

    /// A table (`ps`, `ls -l`) keeps its rows unwrapped until the reader flips it, as React's `outputWraps`. Each row
    /// is laid out with only its own line, so the mapping marks the table in the title (the suite failed on 37e419be:
    /// a lone row cannot be a table, so it wrapped).
    @Test func aTableStaysUnwrapped() throws {
        let wide = String(repeating: "x", count: 400)
        let records = Self.shellTurn(output: "PID   COMMAND\n1     launchd \(wide)\n2     sh", opened: ["crun-1"])
        let blocks = Self.laid(try #require(records.items.first { $0.id == "crun-1" }))
        #expect(blocks.dropFirst().allSatisfy { $0.lines.count <= 1 })
    }

    /// The command wears the colours the page read for it, by a grammar the app has none of.
    @Test func theCommandHasThePagesColours() throws {
        #if DEBUG || CMUX_BENCH_HOOKS
        let command = "for b in 1 2; do seq \"$b\"; done"
        // `for` a keyword, `seq` a function; what is past the last pair is plain.
        let row: [String: Any] = ["id": "c", "v": 1, "k": "line", "label": "Ran a loop", "icon": "tool.shell", "toggle": "toggle", "open": true,
                                  "cmd": command, "cmdInk": [3, 6, 15, 0, 3, 5]]
        let read = try JSONDecoder().decode(AgentPaneMetalPageRow.self, from: JSONSerialization.data(withJSONObject: row))
        let item = AgentPaneMetalPageItem(row: read, above: .none, wrapped: []).item
        #expect(item.ink?.line(at: 0).map { [Int($0.length), Int($0.color)] } == [[3, 6], [15, 0], [3, 5]])
        #endif
    }

    /// A call that returned a picture: the picture covers the whole 34 x 24 chip.
    @Test func theChipPictureCoversTheChip() throws {
        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]
        png += [0, 0, 1, 0x40, 0, 0, 0, 0xC8] // 320 x 200
        let call: [String: Any] = [
            "kind": "read", "status": "completed", "title": "Read shot.png", "locations": [["path": "/tmp/shot.png"]],
            "content": [["type": "content", "content": ["type": "image", "data": Data(png).base64EncodedString()]]],
        ]
        let item = AgentPaneMetalRecords.toolItem(call, id: "cshot")
        #expect(item.imageSize == CGSize(width: 320, height: 200))
        let frame = try #require(Self.laid(item).first?.imageFrame)
        #expect(frame.size == CGSize(width: 34, height: 24))
    }
}

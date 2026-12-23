#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The calls of a server, opened, as the page's rows name their parts (fixture `calls`): one opened to its Raw, one that answers in
/// Markdown, and a script. Up to 7725912b their parts stood and read as any call's output does.
@MainActor @Suite("The page's server calls in Metal")
struct AgentPaneMetalPageCallTests {
    /// Every row of the fixture's last step, in a pane tall enough for all of them.
    private static func opened() async throws -> AgentPaneMetalPageReplay {
        let chat = try AgentPaneMetalPageReplay("calls", size: NSSize(width: 800, height: 2400))
        for step in chat.steps { try await chat.play(step.label) }
        return chat
    }

    /// Where the rows of `ids` (the ends of theirs) begin, were all of the opened run to show: it scrolls in a box, and a row past
    /// the box's foot stands at it.
    private static func tops(_ chat: AgentPaneMetalPageReplay, _ ids: [String]) throws -> [Double] {
        let document = chat.document
        var tops = [0.0]
        for block in 0..<document.blockCount { tops.append(tops[block] + Double(document.laidBlock(block).block.height)) }
        return try ids.map { id in
            let item = try #require(document.items.firstIndex { $0.id == "activity-4|" + id }, "no row \(id)")
            return tops[document.firstBlock(ofItem: item)]
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aCallsPartsStandWhereThePagesDo() async throws {
        let chat = try await Self.opened()
        // Opened, Raw is 16 tall with the call's name 2 under it, then the name's 14 and 12.
        let raw = try Self.tops(chat, ["mcp-1:5", "mcp-1:6", "mcp-1:raw:0", "mcp-1:raw:1", "mcp-2", "mcp-2:1"])
        let steps = zip(raw, raw.dropFirst()).map { $1 - $0 }
        // Its own gap and Raw; the gap and the name; Request with its four lines of 17 in a card; Response with one of 18, and 16 under its
        // card; the 8 of the call that Raw opened, and the next call's line.
        #expect(steps == [18, 28, 108, 68, 40], "\(raw)")
        let script = try Self.tops(chat, ["mcp-3:call:0", "mcp-3:call:1", "mcp-3:call:2", "mcp-3:call:3", "mcp-3:5"])
        // Two lines of a script, a line of what it called with no card, a line each of its result and its log.
        #expect(zip(script, script.dropFirst()).map { $1 - $0 } == [74, 41, 57, 57], "\(script)")
    }

    /// Its colours come with the row: a script's words by what they are, the rest in the text's ink.
    @Test(.timeLimit(.minutes(1)))
    func aScriptComesInItsColours() async throws {
        let chat = try await Self.opened(), document = chat.document
        let script = try #require(document.items.first { $0.id == "activity-4|mcp-3:call:0" })
        let ink = try #require(script.ink)
        // "const" is a keyword.
        #expect(ink.line(at: 0).first.map { [Int($0.length), Int($0.color)] } == [5, 6])
        let second = try #require(script.text.firstIndex(of: 10)) + 1
        #expect(ink.line(at: second).first.map { [Int($0.length), Int($0.color)] } == [6, 6])
    }

    /// Find counts what the call's own parts say, not what Raw says over again.
    @Test(.timeLimit(.minutes(1)))
    func findLeavesOutWhatRawOpened() async throws {
        let chat = try await Self.opened()
        let searched = chat.document.items.filter { $0.id.contains(":raw:") }.map(\.searched)
        #expect(searched == [0..<0, 0..<0, 0..<0, 0..<0])
        #expect(chat.document.items.first { $0.id == "activity-4|mcp-3:call:0" }?.searched == nil)
    }

    /// The page a running command serves is a button on its line, which the page is told of by its own action; one the reader approved
    /// says so.
    @Test(.timeLimit(.minutes(1)))
    func aLineSaysWhatStandsAtItsEnd() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        let rows: [[String: Any]] = [
            ["id": "serve", "v": 1, "k": "line", "label": "water beds", "icon": "tool.shell", "toggle": "toggle", "state": "running",
             "marks": ["page": ["label": "Open http://localhost:5173/", "words": "localhost:5173"]]],
            ["id": "asked", "v": 1, "k": "line", "label": "Ran rake", "icon": "tool.shell", "toggle": "toggle",
             "marks": ["approved": "Approved", "fresh": "New result"]],
            AgentPaneMetalPageReaderTests.end,
        ]
        try await chat.takes(AgentPaneMetalPageReaderTests.whole(rows, session: chat.session, list: 1))
        #expect(chat.rows.map { $0.controls.map(\.label) } == [["water beds", "Open http://localhost:5173/"], ["Ran rake, New result, Approved"]])
        #expect(try await chat.press("water beds", "press:page") == ["id": "serve", "action": "page"])
    }
}
#endif

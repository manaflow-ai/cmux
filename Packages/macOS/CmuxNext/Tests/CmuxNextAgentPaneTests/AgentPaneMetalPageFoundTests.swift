#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// What an opened search or read found is drawn from the page's rows as its cards. Up to 65217beb the app had no such row and
/// dropped every post with one.
@MainActor @Suite("The page's found cards in Metal")
struct AgentPaneMetalPageFoundTests {
    typealias Reader = AgentPaneMetalPageReaderTests

    private static func call(_ id: String, _ label: String, open: Bool = true) -> [String: Any] {
        ["id": id, "v": 1, "k": "line", "label": label, "icon": "tool.search", "toggle": "toggle", "open": open]
    }

    /// Five files of four lines each, of which sixteen rows show.
    private static let search: [String: Any] = {
        let files: [[String: Any]] = (1...5).map { file in
            let lines: [[String: Any]] = (1...4).map { ["n": $0, "t": "oak \(file)-\($0)"] }
            return ["b": "hits", "icon": "file", "t": "bed-\(file).md", "path": "/garden/bed-\(file).md", "opens": true, "lines": lines]
        }
        let fold: [String: Any] = ["more": "Show all 5 files", "less": "Show less", "rows": 16]
        return ["id": "search:out", "v": 1, "k": "found", "label": "20 matches \u{B7} 5 files", "md": files, "fold": fold]
    }()

    /// Show all is the app's own, which the page is not told; a search closed and opened again shows its first rows again.
    @Test(.timeLimit(.minutes(1)))
    func showAllIsTheAppsOwn() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        let rows = [Self.call("search", "Searched for oak"), Self.search, Self.call("next", "Read", open: false), Reader.end]
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        func height() throws -> Double {
            let rows = chat.rows
            return try #require(rows.first { $0.item.id == "next" }).top - (try #require(rows.first { $0.item.id == "search:out" }).top)
        }
        let folded = try height()
        // The counts, three files with their lines and the fourth's name; Show all and the card's own room.
        #expect(folded == Double(2 + 14 + 3 * 106 + 26 + 2 + 24 + 8))
        #expect(try await chat.press("20 matches", "block:3:open:1") == ["id": "search:out", "action": "block:3:open:1"])
        chat.side.view.onControl?("search:out", "unfold")
        while try height() == folded { await chat.drawn() }
        #expect(try height() == Double(2 + 14 + 5 * 106 + 2 + 24 + 8))
        // Closed, then opened again.
        let close: [String: Any] = ["op": "splice", "at": 0, "remove": 2, "rows": [Self.call("search", "Searched for oak", open: false)]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 3, "ops": [close]]))
        let open: [String: Any] = ["op": "splice", "at": 0, "remove": 1, "rows": [Self.call("search", "Searched for oak"), Self.search]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 2, "count": 4, "ops": [open]]))
        #expect(try height() == folded)
    }

    /// A read's lines are numbered as the file numbers them, in a card whose name opens it and whose Copy is the page's.
    @Test(.timeLimit(.minutes(1)))
    func aReadShowsItsLines() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        let peek: [String: Any] = ["b": "peek", "icon": "file.code", "t": "beds.ts", "path": "/garden/beds.ts", "opens": true,
                                   "range": "Lines 98\u{2013}100", "from": 98, "code": "const beds = 4;\n\n+ beds"]
        let read: [String: Any] = ["id": "read:out", "v": 1, "k": "found", "md": [peek]]
        await chat.takes(try Reader.whole([Self.call("read", "Read the beds"), read, Self.call("next", "Read", open: false), Reader.end], session: chat.session, list: 1))
        let drawn = try #require(chat.rows.first { $0.item.id == "read:out" })
        #expect(drawn.item.kind == .diff && drawn.text.contains("const beds = 4;") && drawn.text.contains("+ beds"), "\(drawn.text)")
        #expect(drawn.controls.map(\.action).filter { $0.hasPrefix("block:") } == ["block:0:open", "block:0:copy"])
        #expect(try await chat.press(String(drawn.text.prefix(4)), "block:0:copy") == ["id": "read:out", "action": "block:0:copy"])
    }
}
#endif

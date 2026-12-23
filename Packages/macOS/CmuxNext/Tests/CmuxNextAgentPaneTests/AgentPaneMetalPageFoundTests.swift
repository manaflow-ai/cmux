#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// What an opened search or read found is drawn from the page's rows as its cards, and a long output as its end. Up to 65217beb the
/// app had no such row and dropped every post with one, and an output of any length was drawn from its first line.
@MainActor @Suite("The page's found cards and long outputs in Metal")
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
        let file = 106.0, over = 2.0 + 14, under = 2.0 + 24 + 8
        #expect(folded == over + 3 * file + 26 + under)
        #expect(try await chat.press("20 matches", "block:3:open:1") == ["id": "search:out", "action": "block:3:open:1"])
        chat.side.view.onControl?("search:out", "unfold")
        while try height() == folded { await chat.drawn() }
        let whole = try height()
        #expect(whole == over + 5 * file + under)
        // Closed, then opened again.
        let close: [String: Any] = ["op": "splice", "at": 0, "remove": 2, "rows": [Self.call("search", "Searched for oak", open: false)]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 3, "ops": [close]]))
        let open: [String: Any] = ["op": "splice", "at": 0, "remove": 1, "rows": [Self.call("search", "Searched for oak"), Self.search]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 2, "count": 4, "ops": [open]]))
        #expect(try height() == folded)
    }

    /// Show all under a search in a turn that began above the view keeps its place, and so does the Show less it becomes. Up to
    /// 9f28fcac the search's top did, and the button went.
    @Test(.timeLimit(.minutes(1)))
    func showAllKeepsItsPlaceInALongTurn() async throws {
        let chat = try AgentPaneMetalPageReplay(nil), viewport = chat.side.view.surface.viewport
        let turn = ["one", "two", "three"].flatMap { id -> [[String: Any]] in
            var found = Self.search
            found["id"] = "\(id):out"
            return [Self.call(id, "Searched for \(id)"), found].map { row in row.merging(["row": "turn"]) { $1 } }
        }
        await chat.takes(try Reader.whole(turn + [Reader.end], session: chat.session, list: 1))
        func button(_ label: String) throws -> (ref: TranscriptControlRef, y: Double) {
            _ = viewport.frame()
            let found = stride(from: 0.0, to: viewport.height, by: 0.25).lazy.compactMap { y in
                viewport.control(at: CGPoint(x: 60, y: y)).map { (ref: $0, y: y) }
            }
            let mine = found.first { hit in
                let on = chat.document.control(hit.ref)
                return on?.itemID == "two:out" && on?.control.label == label
            }
            return try #require(mine, "no \(label) in view")
        }
        let item = try #require(chat.document.items.firstIndex { $0.id == "two:out" })
        viewport.setTop(item: item, within: -100)
        let all = try button("Show all 5 files")
        #expect(all.y > 400)
        chat.side.view.press(all.ref)
        while chat.document.items[item].fold?.open != true { await chat.drawn() }
        let less = try button("Show less")
        #expect(abs(less.y - all.y) < 0.5)
        chat.side.view.press(less.ref)
        while chat.document.items[item].fold?.open == true { await chat.drawn() }
        let again = try button("Show all 5 files")
        #expect(abs(again.y - all.y) < 0.5)
    }

    /// Of an output past the page's limits its end shows, as in the page (toolOutputModel.ts `outputTail`), until Show all.
    @Test(.timeLimit(.minutes(1)))
    func aLongOutputShowsItsEnd() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        func printed(_ id: String, _ text: String, tail: [Int] = [400, 40_000]) -> [String: Any] {
            var row = Self.call(id, "Ran \(id)")
            row["cmd"] = "seq"
            row["text"] = text
            row["wrap"] = true
            row["fold"] = ["more": "Show all output", "less": "Show less", "tail": tail] as [String: Any]
            return row
        }
        let rows = [printed("lines", (1...500).map(String.init).joined(separator: "\n") + "\n"), printed("one", String(repeating: "a", count: 40_001)),
                    printed("trees", String(repeating: "\u{1F333}", count: 4), tail: [400, 5]), printed("short", "1\n2"), Reader.end]
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        func text(_ id: String) throws -> String { String(decoding: try #require(chat.document.items.first { $0.id == id }).text, as: UTF8.self) }
        #expect(try text("lines") == "\u{2026}\n" + (101...500).map { "\($0)\n" }.joined())
        #expect(try text("one") == "\u{2026}\n" + String(repeating: "a", count: 40_000))
        // Five of its eight units: half a tree is none.
        #expect(try text("trees") == "\u{2026}\n\u{1F333}\u{1F333}")
        #expect(try text("short") == "1\n2" && chat.document.items.map { $0.fold != nil } == [true, true, true, false, false])
        chat.side.view.onControl?("lines", "unfold")
        while try text("lines").hasPrefix("\u{2026}") { await chat.drawn() }
        #expect(try text("lines").hasPrefix("1\n2\n") && chat.document.items.first?.fold?.open == true)
    }

    /// An output that is Markdown is drawn as the page's blocks of it. Raw is the app's own; what shows of a long one is the page's to
    /// say, in either look.
    @Test(.timeLimit(.minutes(1)))
    func aMarkdownOutputTurnsToItsSource() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        let source = (1...500).map { "Bed **\($0)**" }.joined(separator: "\n\n")
        func blocks(_ beds: ClosedRange<Int>) -> [[String: Any]] { beds.map { ["b": "p", "i": ["Bed ", ["t": "\($0)", "f": 1] as [String: Any]] as [Any]] } }
        func answer(_ beds: ClosedRange<Int>, open: Bool = false) -> [String: Any] {
            var fold: [String: Any] = ["more": "Show all output", "less": "Show less", "tail": [400, 40_000], "press": "all"]
            if open { fold["open"] = true }
            return ["id": "call:out", "v": 1, "k": "result", "head": "Output", "look": "markdown", "raw": "Raw", "wrap": true, "text": source,
                    "md": blocks(beds), "fold": fold]
        }
        await chat.takes(try Reader.whole([Self.call("call", "List the beds"), answer(301...500), Reader.end], session: chat.session, list: 1))
        func item() throws -> TranscriptItem { try #require(chat.document.items.first { $0.id == "call:out" }) }
        func words() throws -> String { String(decoding: try item().text, as: UTF8.self) }
        #expect(try item().leaves?.count == 200 && words().hasPrefix("Bed 301"))
        #expect(!chat.rows.flatMap(\.controls).contains { $0.action == "wrap" })
        chat.side.view.onControl?("call:out", "source")
        while try item().leaves != nil { await chat.drawn() }
        #expect(try words().hasPrefix("\u{2026}\n") && words().hasSuffix("Bed **500**"))
        #expect(chat.rows.flatMap(\.controls).contains { $0.action == "wrap" })
        // Show all is the page's: it sends the row again, still as the reader turned it.
        #expect(try await chat.press("Output", "unfold") == ["id": "call:out", "action": "all"])
        let whole: [String: Any] = ["op": "splice", "at": 1, "remove": 1, "rows": [answer(1...500, open: true)]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 3, "ops": [whole]]))
        #expect(try words() == source && item().fold?.open == true)
        chat.side.view.onControl?("call:out", "source")
        while try item().leaves == nil { await chat.drawn() }
        #expect(try item().leaves?.count == 500 && item().fold?.open == true)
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

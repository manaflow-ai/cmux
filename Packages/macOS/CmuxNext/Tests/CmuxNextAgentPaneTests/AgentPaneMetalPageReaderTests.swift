import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// What stays the reader's while the page's rows draw (``AgentPaneMetalPageRows``): where they read, and which code they wrap.
@Suite("Metal transcript, the reader among the page's rows", .serialized)
@MainActor
struct AgentPaneMetalPageReaderTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Kept = AgentPaneMetalKeptPlaceTests

    /// The chat's whole list in one post, as its page sends it when it opens.
    static func whole(_ rows: [[String: Any]], session: String, list: Int) throws -> String {
        let splice: [String: Any] = ["op": "splice", "at": 0, "remove": 0, "rows": rows]
        return try AgentPaneMetalStreamReplay.frame(["s": session, "g": list, "n": 0, "count": rows.count, "ops": [splice]])
    }

    /// An opened turn whose prompt is record `seq`: its line, a run of three reads (four lines of one row), its reply.
    static func turn(_ seq: Int, reply: String) -> [[String: Any]] {
        let run = "activity-\(seq + 2)"
        func line(_ id: String, _ label: String) -> [String: Any] {
            ["id": id, "v": 1, "k": "line", "row": run, "seq": seq + 2, "label": label, "icon": "tool.read", "toggle": "toggle"]
        }
        let prompt: [String: Any] = ["id": "user-\(seq)", "v": 1, "k": "prompt", "seq": seq, "text": "Prompt \(seq)"]
        let head: [String: Any] = ["id": "worked-user-\(seq)", "v": 1, "k": "head", "label": "Worked for 2s", "toggle": "toggle", "open": true]
        let text: [String: Any] = ["id": "assistant-\(seq + 3)", "v": 1, "k": "text", "seq": seq + 3, "text": reply]
        return [prompt, head, line("run:bed-\(seq)", "Read 3 files"), line("row:bed-\(seq)-1", "Read bed-1.md"),
                line("row:bed-\(seq)-2", "Read bed-2.md"), line("row:bed-\(seq)-3", "Read bed-3.md"), text]
    }

    static var end: [String: Any] { ["id": "end", "v": 0, "k": "end"] }

    /// Where the reader leaves the chat: points into a drawn row, and the page's row and record that is.
    nonisolated struct Place: Sendable {
        var item: String, within: Double, row: String, seq: Int
    }

    nonisolated static let places = [Place(item: "assistant-14", within: 1500, row: "assistant-14", seq: 14),
                         Place(item: "row:bed-6-2", within: 10, row: "activity-8", seq: 8)]

    /// Read in Metal only, a place is kept by the page's own row and record, inside a long reply or on a later line of a run.
    /// The next opening draws the kept rows there in its first frame, and the page's rows change nothing on screen.
    @Test(.timeLimit(.minutes(1)), arguments: places)
    func aPlaceIsKeptByThePagesRow(_ at: Place) async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let picks = AgentPaneMetalSoloTests.store(file: state.appending(path: "tunables.json"))
        let session = "page-place-\(UUID().uuidString)"
        let rows = Self.turn(1, reply: "Reply 1.") + Self.turn(6, reply: "Reply 6.") + Self.turn(11, reply: Kept.guide) + [Self.end]

        let first = try Replay(nil, session: session, solo: picks)
        try await first.takes(Self.whole(rows, session: session, list: 1))
        #expect(first.side.placeHow == "end")
        first.side.view.surface.onFrame?()
        let document = first.document
        let item = try #require(document.items.firstIndex { $0.id == at.item })
        for block in 0 ..< document.blockCount { _ = document.laidBlock(block) }
        first.side.view.surface.setOffset(document.top(of: document.firstBlock(ofItem: item)) + at.within, byReader: true)
        let left = try Kept.top(first.side)
        first.side.view.surface.onFrame?()
        // The hidden page still says where it opened.
        let wake = first.pane.metalPlaced(AgentPaneWakeState(scrollAnchor: AgentPaneScrollAnchor(rowId: "user-1", offset: 0, seq: 1)))
        #expect(wake.scrollAnchor?.rowId == at.row)
        #expect(wake.scrollAnchor?.seq == at.seq)

        let again = try Replay(nil, session: session, wake: wake, solo: picks)
        await again.side.rows.opening?.value
        await again.drawn()
        #expect(again.side.placeHow == "row")
        let opened = try Kept.top(again.side)
        #expect(opened.text == left.text && abs(opened.y - left.y) < 0.5, "opened on \(opened), left on \(left)")
        try await again.takes(Self.whole(rows, session: session, list: 2))
        let loaded = try Kept.top(again.side)
        #expect(loaded.text == left.text && abs(loaded.y - left.y) < 0.5, "the page moved it to \(loaded) from \(left)")
    }

    /// Whether each code card, then each output, of the chat scrolls sideways.
    static func scrolls(_ chat: Replay) -> [Bool] {
        let document = chat.document
        return [BlockKind.codeLine, .toolLine].flatMap { kind in
            (0 ..< document.blockCount).filter { document.blocks[$0].kind == kind && document.lineRun($0).lowerBound == $0 }.map {
                _ = document.laidBlock($0)
                return chat.side.view.surface.viewport.sidewaysBox(ofBlock: $0) != nil
            }
        }
    }

    /// Wrap lines wraps one code card of a message and leaves the others scrolling, while the message goes on streaming; a
    /// Shell card's is the page's, one choice for every output, and its lines follow what the page sends.
    @Test(.timeLimit(.minutes(1)))
    func wrapLinesIsOneCardsOwn() async throws {
        let wide = "let beds = [" + String(repeating: "\"north\", ", count: 30) + "]"
        let above = "First.\n\n```swift\n\(wide)\nlet one = 1\n```\n\nSecond.\n\n", card = "wrap:\(above.utf8.count)"
        let chat = try Replay(nil)
        func list(_ version: Int, wrap: Bool) -> [String: Any] {
            ["id": "row:list", "v": version, "k": "line", "row": "activity-2", "seq": 2, "label": "Listed beds", "icon": "tool.shell",
             "toggle": "toggle", "open": true, "cmd": "cat beds.txt", "text": wide + "\ndone", "wrap": wrap]
        }
        let rows: [[String: Any]] = [
            ["id": "user-1", "v": 1, "k": "prompt", "seq": 1, "text": "Plan the beds."],
            list(1, wrap: true),
            ["id": "assistant-3", "v": 1, "k": "text", "seq": 3, "text": above + "```swift\n\(wide)\nlet two = 2\n```\n\nThird"],
            Self.end,
        ]
        try await chat.takes(Self.whole(rows, session: chat.session, list: 1))
        #expect(Self.scrolls(chat) == [true, true, false])
        func wrap(_ item: String, _ action: String) async throws {
            let was = Self.scrolls(chat), row = try #require(chat.rows.first { $0.item.id == item })
            try #require(row.controls.contains { $0.action == action }, "\(row.controls.map(\.action))")
            chat.side.view.onControl?(item, action)
            while Self.scrolls(chat) == was { await chat.drawn() }
        }
        try await wrap("assistant-3", card)
        #expect(Self.scrolls(chat) == [true, false, false])
        #expect(try await chat.press("Listed beds", "wrap") == ["id": "row:list", "action": "wrap"])
        #expect(Self.scrolls(chat) == [true, false, false], "the app answered for the page")
        let flat: [String: Any] = ["op": "splice", "at": 1, "remove": 1, "rows": [list(2, wrap: false)]]
        try await chat.takes(AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 4, "ops": [flat]]))
        #expect(Self.scrolls(chat) == [true, false, true])

        let more: [String: Any] = ["op": "text", "at": 2, "id": "assistant-3", "add": " and more."]
        try await chat.takes(AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 2, "count": 4, "ops": [more]]))
        #expect(chat.lines.contains { $0.hasSuffix("Third and more.") })
        #expect(Self.scrolls(chat) == [true, false, true])
        try await wrap("assistant-3", card)
        #expect(Self.scrolls(chat) == [true, true, true])
    }
}
#endif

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

    /// A chat of three opened turns opened again at its first prompt, where its last pane left it, with the rows kept then.
    /// Its page loads it from its end: list 2 has only the last turn so far.
    private func reopenedAtItsTop() async throws -> (chat: Replay, older: [[String: Any]], state: URL) {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-top-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let picks = AgentPaneMetalSoloTests.store(file: state.appending(path: "tunables.json"))
        let session = "page-top-\(UUID().uuidString)"
        let older = Self.turn(1, reply: "Reply 1.") + Self.turn(6, reply: "Reply 6."), last = Self.turn(11, reply: Kept.guide) + [Self.end]
        let first = try Replay(nil, session: session, solo: picks)
        try await first.takes(Self.whole(older + last, session: session, list: 1))
        let wake = AgentPaneWakeState(scrollAnchor: AgentPaneScrollAnchor(rowId: "user-1", offset: 0, seq: 1))
        let again = try Replay(nil, session: session, wake: wake, solo: picks)
        await again.side.rows.opening?.value
        await again.drawn()
        #expect(again.side.placeHow == "row")
        #expect(again.side.view.surface.viewport.offset < 1)
        try await again.takes(Self.whole(last, session: session, list: 2))
        await again.side.rows.settling?.value
        await again.drawn()
        return (again, older, state)
    }

    /// Metal only, the page is told the row at the top of the view as the reader scrolls up, for its older history: what it then sends
    /// lands over that row, which stays where it is.
    @Test(.timeLimit(.minutes(1))) func olderHistoryLandsOverARowThePageHeardOf() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-top-row-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try Replay(nil, solo: AgentPaneMetalSoloTests.store(file: file))
        let older = Self.turn(1, reply: Kept.guide) + Self.turn(6, reply: Kept.guide), last = Self.turn(11, reply: Kept.guide) + [Self.end]
        await chat.takes(try Self.whole(last, session: chat.session, list: 1))
        chat.frame()
        let surface = chat.side.view.surface
        surface.setOffset(0, byReader: true)
        chat.frame()
        let opened = try await chat.told("top")
        #expect(opened["top"] as? String == "user-11" && opened["within"] as? Double == 0)
        let before = try Kept.top(chat.side)
        let splice: [String: Any] = ["op": "splice", "at": 0, "remove": 0, "rows": older]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": older.count + last.count, "ops": [splice]]))
        chat.frame()
        let after = try Kept.top(chat.side)
        #expect(after.text == before.text && abs(after.y - before.y) < 0.5, "\(after) was \(before)")
        // A line of a run is the transcript row it is of. The view is at its top or the room over it, 32 px over where a chat's first
        // row stands.
        let line = try #require(chat.document.items.firstIndex { $0.id == "run:bed-6" })
        let top = chat.document.top(of: chat.document.firstBlock(ofItem: line))
        surface.setOffset(top, byReader: true)
        chat.frame()
        let run = try await chat.told("top")
        let within = try #require(run["within"] as? Double)
        #expect(run["top"] as? String == "activity-8" && within > 0 && within <= 32, "\(run)")
        // From the chat's end, where the page went too, the same place is news again.
        surface.viewport.followEnd()
        chat.frame()
        surface.setOffset(top, byReader: true)
        chat.frame()
        #expect(try await chat.said("top") as? String == "activity-8")
    }

    /// Metal only, the page's prompt rail and what it hears the wheel over ask the app to go (metalRows/moveApp.ts): a prompt to its
    /// place under the view's top and lit, and the reader so far on from there. Neither leaves them following the chat's end.
    @Test(.timeLimit(.minutes(1))) func thePagesRailMovesTheAppsReader() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-rail-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try Replay(nil, solo: AgentPaneMetalSoloTests.store(file: file))
        let rows = Self.turn(1, reply: Kept.guide) + Self.turn(6, reply: Kept.guide) + Self.turn(11, reply: Kept.guide) + [Self.end]
        await chat.takes(try Self.whole(rows, session: chat.session, list: 1))
        chat.frame()
        let viewport = chat.side.view.surface.viewport
        #expect(viewport.followsBottom)
        func goes(_ go: [String: Any], _ n: Int) async throws {
            await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": n, "count": rows.count, "ops": [[String: Any]](), "go": go]))
            chat.frame()
        }
        try await goes(["row": "user-6", "under": 35, "flash": true], 1)
        let place = try await chat.told("top")
        // 35 under the view's top is 3 over where the first row of a chat stands.
        #expect(place["top"] as? String == "user-6" && place["within"] as? Double == -3 && !viewport.followsBottom)
        let landed = viewport.offset
        try await goes(["by": 25.5], 2)
        #expect(abs(viewport.offset - landed - 25.5) < 0.01)
        let later = try await chat.told("top")
        #expect(later["top"] as? String == "user-6" && later["within"] as? Double == 22.5, "\(later)")
    }

    /// A page far up a long chat holds the turns around its reader. The last of them is not the chat's end: what comes next lands under
    /// the line they are on, which stays where it is, and the page is told they are at the end only once they are at the chat's.
    @Test(.timeLimit(.minutes(1))) func theFootOfAListThatEndsEarlyIsNotTheChatsEnd() async throws {
        let chat = try Replay(nil)
        let first = Self.turn(1, reply: Kept.guide) + Self.turn(6, reply: Kept.guide), last = Self.turn(11, reply: Kept.guide) + [Self.end]
        var opened = try #require(try JSONSerialization.jsonObject(with: Data(Self.whole(first, session: chat.session, list: 1).utf8)) as? [String: Any])
        opened["goesOn"] = true
        await chat.takes(try AgentPaneMetalStreamReplay.frame(opened))
        chat.frame()
        let surface = chat.side.view.surface
        surface.setOffset(0, byReader: true)
        chat.frame()
        surface.setOffset(chat.document.totalHeight, byReader: true)
        chat.frame()
        #expect(surface.viewport.isAtBottom && !surface.viewport.followsBottom)
        let before = try Kept.top(chat.side)
        let splice: [String: Any] = ["op": "splice", "at": first.count, "remove": 0, "rows": last]
        let rest: [String: Any] = ["s": chat.session, "g": 1, "n": 1, "count": first.count + last.count, "goesOn": false, "ops": [splice]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(rest))
        chat.frame()
        let after = try Kept.top(chat.side)
        #expect(after.text == before.text && abs(after.y - before.y) < 0.5, "\(after) was \(before)")
        surface.setOffset(chat.document.totalHeight, byReader: true)
        chat.frame()
        #expect(surface.viewport.followsBottom)
    }

    /// The page's posts after its first one in list 2: `rows` put over what it has, `sent` with a prompt the reader sent.
    private static func more(_ rows: [[String: Any]], count: Int, session: String, sent: Bool = false) throws -> String {
        let ops: [[String: Any]] = rows.isEmpty ? [] : [["op": "splice", "at": 0, "remove": 0, "rows": rows]]
        var post: [String: Any] = ["s": session, "g": 2, "n": 1, "count": count, "ops": ops]
        if sent { post["sent"] = true }
        return try AgentPaneMetalStreamReplay.frame(post)
    }

    /// The page's first rows are a chat's last ones. A reader at the chat's top stays there, on the rows kept from the last
    /// opening, until the page's list has the row they are on, and then draws the page's with nothing moving (verify
    /// 768eb1fe: every relaunch at the top went near the end about 5 s in).
    @Test(.timeLimit(.minutes(1)))
    func aReaderAtTheTopStaysThereWhileThePageLoadsTheChatFromItsEnd() async throws {
        let (chat, older, state) = try await reopenedAtItsTop()
        defer { try? FileManager.default.removeItem(at: state) }
        let top = try Kept.top(chat.side), lines = chat.lines
        #expect(top.text.hasPrefix("Prompt 1") && !chat.side.view.surface.viewport.followsBottom, "it went to \(top)")
        #expect(chat.side.rows.drawn == 0)
        try await chat.takes(Self.more(older, count: older.count + 8, session: chat.session))
        #expect(chat.side.rows.drawn == 2, "the page's whole list is not drawn")
        let loaded = try Kept.top(chat.side)
        #expect(loaded.text == top.text && abs(loaded.y - top.y) < 0.5, "the page moved it to \(loaded) from \(top)")
        #expect(chat.lines == lines)
    }

    /// Going to the end is not waiting for a row above: the page's rows are drawn there at once.
    @Test(.timeLimit(.minutes(1)))
    func aReaderWhoGoesToTheEndGetsThePagesRowsAtOnce() async throws {
        let (chat, _, state) = try await reopenedAtItsTop()
        defer { try? FileManager.default.removeItem(at: state) }
        let viewport = chat.side.view.surface.viewport
        chat.side.view.surface.setOffset(chat.document.totalHeight, byReader: true)
        chat.side.view.surface.onFrame?()
        await chat.side.rows.settling?.value
        await chat.drawn()
        #expect(chat.side.rows.drawn == 2)
        #expect(viewport.followsBottom && viewport.isAtBottom)
        #expect(chat.lines.first == "Prompt 11", "\(chat.lines.prefix(2))")
    }

    /// A prompt sent from the composer while scrolled up goes to the chat's end, before its row is there and with the page
    /// still loading (verify 768eb1fe: Metal stayed where it was and React went to the new turn).
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aPromptSentWhileScrolledUpGoesToTheEnd(_ loading: Bool) async throws {
        let (chat, older, state) = try await reopenedAtItsTop()
        defer { try? FileManager.default.removeItem(at: state) }
        if !loading { try await chat.takes(Self.more(older, count: older.count + 8, session: chat.session)) }
        let viewport = chat.side.view.surface.viewport
        #expect(!viewport.followsBottom)
        let count = loading ? 8 : older.count + 8
        var post = try #require(try JSONSerialization.jsonObject(with: Data(Self.more([], count: count, session: chat.session, sent: true).utf8))
            as? [String: Any])
        post["n"] = loading ? 1 : 2
        try await chat.takes(AgentPaneMetalStreamReplay.frame(post))
        #expect(viewport.followsBottom && viewport.isAtBottom)
        #expect(chat.side.rows.drawn == 2)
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

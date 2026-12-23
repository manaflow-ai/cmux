#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// Find in Chat while the app draws the transcript. The page finds the matches and says which one the reader is on; up to b0244d9b
/// it scrolled and marked only its own transcript, hidden under the app's, so in Metal only Find did nothing the reader saw.
@MainActor @Suite("The page's Find in Metal")
struct AgentPaneMetalPageFindTests {
    typealias Reader = AgentPaneMetalPageReaderTests

    private static func reply(_ id: String, _ words: String) -> [String: Any] { ["id": id, "v": 1, "k": "text", "text": words] }

    private static func filler(_ id: String) -> [String: Any] {
        reply(id, String(repeating: "Rake the beds before the frost comes.\n\n", count: 60))
    }

    private static func find(_ words: String, step: String = "1", rows: [String]? = nil, nth: Int = 0) -> [String: Any] {
        var find: [String: Any] = ["q": words, "step": step, "nth": nth, "colors": [[255, 0, 0, 0.5], [0, 255, 0, 1], [0, 0, 255, 1]]]
        if let rows { find["rows"] = rows }
        return find
    }

    private static func post(_ chat: AgentPaneMetalPageReplay, list: Int = 1, _ n: Int, count: Int, ops: [[String: Any]] = [], find: [String: Any]) throws -> String {
        try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": list, "n": n, "count": count, "ops": ops, "find": find])
    }

    /// Where row `id` is in the view after a frame.
    private static func top(_ id: String, _ chat: AgentPaneMetalPageReplay) throws -> Double {
        chat.frame()
        let item = try #require(chat.document.items.firstIndex { $0.id == id })
        return chat.document.top(of: chat.document.firstBlock(ofItem: item)) - chat.side.view.surface.viewport.offset
    }

    /// The view goes to the match the page names, which no row need change for, once the row that hid it has opened too. Closed, Find
    /// leaves the reader where they are.
    @Test(.timeLimit(.minutes(1)))
    func theViewGoesToThePagesMatch() async throws {
        let chat = try AgentPaneMetalPageReplay(nil), viewport = chat.side.view.surface.viewport
        let rows = [Self.reply("first", "The oak goes north."), Self.filler("a"), Self.reply("call", "Closed."), Self.filler("b"), Reader.end]
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        chat.frame()
        #expect(viewport.followsBottom && viewport.offset > 600)
        await chat.takes(try Self.post(chat, 1, count: 5, find: Self.find("oak", rows: ["first"])))
        let first = try Self.top("first", chat)
        #expect((0..<600).contains(first) && !viewport.followsBottom, "\(first)")
        // The next match is in a row that opens a post later than the step to it.
        await chat.takes(try Self.post(chat, 2, count: 5, find: Self.find("oak", step: "2")))
        #expect(try Self.top("first", chat) == first)
        let open: [String: Any] = ["op": "splice", "at": 2, "remove": 1, "rows": [Self.reply("call", "Open, with an oak.")]]
        await chat.takes(try Self.post(chat, 3, count: 5, ops: [open], find: Self.find("oak", step: "2", rows: ["call"])))
        let second = try Self.top("call", chat)
        #expect((150...250).contains(second), "\(second)")
        await chat.takes(try Self.post(chat, 4, count: 5, find: Self.find("")))
        #expect(try Self.top("call", chat) == second)
    }

    /// The page's colours and words reach the view as they are; what the page cannot say is no Find.
    @Test func whatThePageLooksFor() throws {
        func look(_ find: [String: Any]) throws -> TranscriptFind? {
            let data = try JSONSerialization.data(withJSONObject: find)
            return try JSONDecoder().decode(AgentPaneMetalPageBatch.Find.self, from: data).look
        }
        let colors = TranscriptFind.Colors(match: RGBA(1, 0, 0, 0.5), current: RGBA(0, 1, 0, 1), ink: RGBA(0, 0, 1, 1))
        #expect(try look(Self.find("oak", step: "7", rows: ["a", "c"], nth: 2))
            == TranscriptFind(words: "oak", current: .init(first: "a", last: "c", nth: 2), step: "7", colors: colors))
        #expect(try look(Self.find("oak")) == TranscriptFind(words: "oak", current: nil, step: "1", colors: colors))
        #expect(try look(Self.find("")) == nil)
        #expect(try look(["q": "oak"]) == nil)
    }

    /// A call's line is read only where the page reads it.
    @Test(.timeLimit(.minutes(1)))
    func aCallsLineSaysWhatFindReads() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        let ran: [String: Any] = ["id": "ran", "v": 1, "k": "line", "label": "Ran oak", "icon": "tool.shell", "toggle": "toggle", "find": [4, 7]]
        let read: [String: Any] = ["id": "read", "v": 1, "k": "line", "label": "Read 3 files", "icon": "tool.read", "toggle": "toggle"]
        await chat.takes(try Reader.whole([ran, read, Reader.end], session: chat.session, list: 1))
        #expect(chat.document.items.prefix(2).map(\.searched) == [4..<7, nil])
    }

    /// Find starts at the reader's place, which is where the app's view rests, not where the page's hidden transcript is.
    @Test(.timeLimit(.minutes(1)))
    func thePageIsToldTheReadersRow() async throws {
        let chat = try AgentPaneMetalPageReplay(nil)
        await chat.takes(try Reader.whole([Self.filler("a"), Self.filler("b"), Self.filler("c"), Reader.end], session: chat.session, list: 1))
        chat.side.view.surface.setOffset(0, byReader: true)
        chat.frame()
        #expect(try await chat.readerRow() == "a")
    }
}
#endif

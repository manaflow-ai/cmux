import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// "3 new messages" where the reader left the chat (webviews metalRows/unread.ts), and what the page is told of it: Metal drew the
/// gap empty, and the page, whose own rows are hidden, never learned that it had been seen.
@MainActor @Suite("Metal transcript, what came since the reader looked", .serialized)
struct AgentPaneMetalPageUnreadTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    private static let news: Json = ["label": "3 new messages", "word": "New"]
    private static let prompt = Room.row("p", "prompt", ["text": "Water the beds.", "buttons": [Room.copy]])

    private static func since(_ above: Double, _ fields: Json = [:]) -> Json {
        Room.row("since:new", "note", (["look": "new", "quiet": true, "above": above] as Json).merging(news) { $1 }.merging(fields) { $1 })
    }

    /// It stands in the gap, its middle on the gap's, and moves nothing.
    @Test func theLineIsInTheMiddleOfItsGap() throws {
        let rows = [Room.row("a", "text", ["text": "The beds are wet."]), Self.since(8), Room.row("b", "text", ["text": "The moss is not.", "above": 32])]
        let items = try Room.list(rows).whole.items, plain = try Room.list([rows[0], rows[2]]).whole.items
        #expect(try Room.places(items)["b"] == Room.places(plain)["b"])
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(items)
        let document = view.surface.document, line = document.firstBlock(ofItem: 1)
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        let rule = try #require(document.laidBlock(line).block.rects.first).rect
        let over = document.top(of: line) + Double(rule.midY), end = document.top(of: line)
        #expect(over - end == 16, "\(over - end)")
    }

    /// Under a message of the person's it is no part of what the message waits for: its buttons stand where they do without it.
    @Test func itMovesNoPromptsButtons() throws {
        let reply = Room.row("b", "text", ["text": "The beds are wet.", "above": 32])
        let with = try Room.list([Self.prompt, Self.since(8, ["trailing": true]), reply]).whole.items
        let without = try Room.list([Self.prompt, reply]).whole.items
        #expect(with[0].offer != nil && with[0].offer == without[0].offer)
        #expect(try Room.places(with)["b"] == Room.places(without)["b"])
    }

    /// The page is told where the line is when that changes, a header's too, and once more for a line of its own.
    @Test(.timeLimit(.minutes(1))) func thePageIsToldWhereItIs() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-unread-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try Replay(nil, solo: Solo.store(file: file)), viewport = chat.side.view.surface.viewport
        let words = (1...60).map { "Bed \($0) is wet." }.joined(separator: "\n\n")
        let rows = [Self.prompt, Self.since(8, ["trailing": true]), Room.row("b", "text", ["text": words, "above": 32]), Room.row("c", "text", ["text": words, "above": 24])]
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        viewport.setOffset(viewport.maxOffset, byReader: true)
        chat.frame()
        #expect(try await chat.said("unread") as? String == "above")
        viewport.setOffset(0, byReader: true)
        chat.frame()
        #expect(try await chat.said("unread") as? String == "in")

        // It went, and later messages begin with a turn's header, under what shows.
        let head = Room.row("h", "head", ["label": "Worked for 5s", "toggle": "toggle", "news": Self.news, "above": 32])
        let ops: [Json] = [["op": "splice", "at": 3, "remove": 0, "rows": [head]], ["op": "splice", "at": 1, "remove": 1, "rows": [Json]()]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 4, "ops": ops]))
        chat.frame()
        #expect(try await chat.said("unread") as? String == "below")
    }
}
#endif

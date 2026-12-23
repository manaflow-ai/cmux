import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The colours of the code near the reader come from the page, which has every language's grammar (``AgentPaneMetalPageInks``).
@Suite("Metal transcript, code colours from the page", .serialized)
@MainActor
struct AgentPaneMetalPageInkTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Reader = AgentPaneMetalPageReaderTests
    typealias Markdown = AgentPaneMetalPageMarkdownTests

    private static func card(_ code: String) -> [String: Any] { ["b": "c", "lang": "yaml", "label": "yaml", "wrap": false, "code": code] }

    private static func file(_ text: String) -> [String: Any] {
        ["id": "file", "v": 1, "k": "diff", "seq": 3, "label": "beds.yaml", "open": true, "toggle": "toggle", "bare": [0], "text": text]
    }

    /// Post `n` of list 1: `rows` in the place of the first ones, and `ink`.
    private static func post(_ chat: Replay, _ n: Int, _ rows: [[String: Any]] = [], count: Int, ink: [[String: Any]] = []) throws -> String {
        let ops: [[String: Any]] = rows.isEmpty ? [] : [["op": "splice", "at": 0, "remove": rows.count, "rows": rows]]
        return try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": n, "count": count, "ops": ops, "ink": ink])
    }

    /// How many colours each line of code, then each of a patch, is drawn in; a card's first line has its header's words too.
    private static func colours(_ chat: Replay) -> [Int] {
        let document = chat.document
        return [BlockKind.codeLine, .diffLine].flatMap { kind in
            (0 ..< document.blockCount).filter { document.blocks[$0].kind == kind && !document.laidBlock($0).block.lines.isEmpty }
                .map { Set(document.laidBlock($0).block.glyphs.map(\.color)).count }
        }
    }

    /// The page is asked for the code within a screen of the reader, once, and for the rest once they come near it.
    @Test(.timeLimit(.minutes(1)))
    func thePageIsAskedForTheCodeNearTheReader() async throws {
        let chat = try Replay(nil), far = Array(repeating: "A long walk past the beds.", count: 40).joined(separator: "\n")
        let mark = UUID().uuidString
        var rows = [Markdown.reply("first", [Markdown.paragraph("One"), Self.card("bed: \(mark)")])]
        for index in 0 ..< 6 { rows.append(Markdown.reply("far-\(index)", [Markdown.paragraph(far)])) }
        var open = Self.card("bed: [")
        open["open"] = true
        let list: [String: Any] = ["b": "l", "items": [["i": "north", "c": [Self.card("north: \(mark)")]]]]
        rows += [Markdown.reply("last", [Self.card("last: \(mark)"), list, open]),
                 Self.file("--- a/beds.yaml\n+++ b/beds.yaml\n@@ -1 +1 @@\n-a: \(mark)\n+b: \(mark)\n"), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        chat.side.view.surface.onFrame?()
        chat.side.view.surface.onFrame?()
        // The fence still open is not coloured.
        #expect(Set(try await chat.inkAsk()) == ["last 0", "last 1.0.0", "file "])
        chat.side.view.surface.setOffset(0, byReader: true)
        chat.side.view.surface.onFrame?()
        #expect(try await chat.inkAsk() == ["first 1"])
    }

    /// An answer recolours the code where it stands. One read from other words is dropped; a row the page sends again and a chat
    /// opened again have their colours at once.
    @Test(.timeLimit(.minutes(1)))
    func anAnswerColoursItsCode() async throws {
        let chat = try Replay(nil), mark = UUID().uuidString
        let code = "top: 1\n\u{1F331}: \(mark)", patch = "--- a/beds.yaml\n+++ b/beds.yaml\n@@ -1 +1 @@\n-a: \(mark)\n+b: \(mark)\n"
        let rows = [Markdown.reply("reply", [Markdown.paragraph("Beds:"), Self.card(code)]), Self.file(patch), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        #expect(Self.colours(chat) == [1, 1, 1, 1])
        let height = chat.document.totalHeight
        let card: [String: Any] = ["id": "reply", "at": "1", "n": code.utf16.count, "runs": [0, 1, 2, 7]]
        var stale = card
        stale["n"] = code.utf16.count + 1
        try await chat.takes(Self.post(chat, 1, count: 3, ink: [stale]))
        #expect(Self.colours(chat) == [1, 1, 1, 1])
        let file: [String: Any] = ["id": "file", "at": "", "n": patch.utf16.count, "runs": [1, 1, 7, 2, 1, 7, 3, 4]]
        try await chat.takes(Self.post(chat, 2, count: 3, ink: [card, file]))
        #expect(Self.colours(chat) == [1, 2, 2, 3])
        #expect(chat.document.totalHeight == height)
        try await chat.takes(Self.post(chat, 3, Array(rows.prefix(2)), count: 3))
        #expect(Self.colours(chat) == [1, 2, 2, 3])

        let again = try Replay(nil)
        try await again.takes(Reader.whole(rows, session: again.session, list: 1))
        #expect(Self.colours(again) == [1, 2, 2, 3])
    }

    /// The lines a read opened to are asked for and coloured too, and stay so when the page sends them again. Up to 5df53f70 they had
    /// only the app's own colours, which it has none of for most languages.
    @Test(.timeLimit(.minutes(1)))
    func aReadsLinesHaveThePagesColours() async throws {
        let chat = try Replay(nil), code = "top: 1\nbed: \(UUID().uuidString)"
        let call: [String: Any] = ["id": "read", "v": 1, "k": "line", "label": "Read beds.yaml", "icon": "tool.read", "toggle": "toggle", "open": true]
        let peek: [String: Any] = ["b": "peek", "icon": "file.code", "t": "beds.yaml", "path": "/garden/beds.yaml", "range": "Lines 4-5", "from": 4, "code": code]
        let rows = [call, ["id": "read:out", "v": 1, "k": "found", "md": [peek]], Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        let plain = Self.colours(chat)
        chat.side.view.surface.onFrame?()
        #expect(try await chat.inkAsk() == ["read:out 0"])
        let answer: [String: Any] = ["id": "read:out", "at": "0", "n": code.utf16.count, "runs": [1, 3, 7, 0]]
        try await chat.takes(Self.post(chat, 1, count: 3, ink: [answer]))
        #expect(plain.count == 2 && Self.colours(chat) == [plain[0] + 1, plain[1]])
        try await chat.takes(Self.post(chat, 2, Array(rows.prefix(2)), count: 3))
        #expect(Self.colours(chat) == [plain[0] + 1, plain[1]])
    }
}
#endif

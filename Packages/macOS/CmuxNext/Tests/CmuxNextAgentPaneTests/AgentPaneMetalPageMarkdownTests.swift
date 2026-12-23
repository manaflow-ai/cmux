import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// Replies drawn from the page's own reading of their Markdown (`md`): what the page sends for every block, chip and nesting
/// it draws, and for a reply as it streams (`Tests/Fixtures/MetalTranscript/page-markdown.json`, which the page's own code
/// writes from invented text).
@Suite("Metal transcript, the page's Markdown", .serialized)
@MainActor
struct AgentPaneMetalPageMarkdownTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Reader = AgentPaneMetalPageReaderTests

    nonisolated static func fixture() throws -> [String: Any] {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: tests.appending(path: "Fixtures/MetalTranscript/page-markdown.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Every string under `key` in `value`, in order.
    static func all(_ key: String, in value: Any) -> [String] {
        if let object = value as? [String: Any] {
            return ((object[key] as? String).map { [$0] } ?? []) + object.keys.sorted().flatMap { all(key, in: object[$0] ?? 0) }
        }
        return (value as? [Any])?.flatMap { all(key, in: $0) } ?? []
    }

    /// The words of `value`'s inline text (`i`, a table's cells), plain or in spans.
    static func words(_ value: Any) -> [String] {
        if let words = value as? String { return [words] }
        if let list = value as? [Any] { return list.flatMap(words) }
        guard let object = value as? [String: Any] else { return [] }
        if let words = object["t"] as? String { return [words, object["after"] as? String ?? "", object["range"] as? String ?? ""] + ["code", "lines"].flatMap { object[$0].map(Self.words) ?? [] } }
        return ["i", "c", "items", "head", "rows", "code"].flatMap { object[$0].map(words) ?? [] }
    }

    static func packed(_ text: String) -> String { InlineRoom.words(text).filter { !$0.isWhitespace } }

    /// A paragraph as the page sends one, and a reply's row of `blocks`.
    static func paragraph(_ words: Any) -> [String: Any] { ["b": "p", "i": words] }

    static func reply(_ id: String, _ blocks: [[String: Any]], asks: Bool = false) -> [String: Any] {
        var row: [String: Any] = ["id": id, "v": 1, "k": "text", "seq": 1, "md": blocks]
        if asks { row["asks"] = true }
        return row
    }

    // MARK: What it draws

    /// Every row the page can send draws all its words, its chips' actions and its links' addresses.
    @Test(.timeLimit(.minutes(1)), arguments: ["blocks", "spans", "nested", "others", "prompts", "found"])
    func everyReadingDrawsItsWordsAndItsActions(_ part: String) async throws {
        let cases = try #require(try Self.fixture()[part] as? [[String: Any]])
        try #require(!cases.isEmpty)
        let chat = try Replay(nil)
        let rows = try cases.map { try #require($0["row"] as? [String: Any]) }
        try await chat.takes(Reader.whole(rows + [Reader.end], session: chat.session, list: 1))
        let document = chat.document
        var wrong: [String] = []
        for (index, row) in rows.enumerated() {
            let blocks = document.itemRange(ofItem: index).map { document.laidBlock($0).block }
            let id = row["id"] as? String ?? "", shown = Self.packed((document.presenter.accessibilityKind(document.items[index]) ?? "") + blocks.map(\.text).joined())
            let missing = Self.words(row["md"] ?? 0).map(Self.packed).filter { !$0.isEmpty && !shown.contains($0) }
            if !missing.isEmpty { wrong.append("\(id) lacks \(missing) in \(shown)") }
            let actions = Set(blocks.flatMap(\.controls).map(\.action)), links = Set(blocks.flatMap(\.links))
            for press in Self.all("press", in: row) where !actions.contains("press:" + press) { wrong.append("\(id) has no \(press) in \(actions)") }
            if Self.all("press", in: row).isEmpty {
                for href in Self.all("href", in: row) where !links.contains(href) { wrong.append("\(id) has no link to \(href)") }
            }
            if blocks.contains(where: { $0.height <= 0 }) { wrong.append("\(id) has a block of no height") }
        }
        #expect(wrong.isEmpty, "\(wrong.prefix(12).joined(separator: "\n"))")
        // Its chips' icons are the pack's drawings.
        for icon in Set((0..<document.blockCount).flatMap { document.laidBlock($0).block.icons.map(\.name) }) where icon.hasPrefix("cmux-icon:") { #expect(AgentPaneMetalIcons.draw(icon, CGSize(width: 14, height: 14), 1) != nil, "\(icon) is not drawn") }
    }

    /// As a reply streams, after every post the view shows what the page's list drawn whole would: no block left from before,
    /// none missing, each at its place.
    @Test(.timeLimit(.minutes(1)))
    func aStreamingReplyIsAlwaysAsOneDrawnWhole() async throws {
        let stream = try #require(try Self.fixture()["stream"] as? [String: Any])
        let posts = try #require(stream["posts"] as? [[String: Any]])
        let chat = try Replay(nil, session: try #require(posts.first?["s"] as? String) + "-" + UUID().uuidString)
        var list = AgentPaneMetalPageList(), kinds: Set<String> = []
        // The turn's line says how long it has run: both read one clock.
        let now = 1_795_237_202_500.0
        chat.now = now
        for (step, post) in posts.enumerated() {
            var post = post
            post["s"] = chat.session
            for op in post["ops"] as? [[String: Any]] ?? [] { kinds.insert(op["op"] as? String ?? "") }
            let text = try AgentPaneMetalStreamReplay.frame(post)
            try await chat.takes(text)
            guard case .ops = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(text.utf8))) else {
                Issue.record("post \(step) is lost")
                return
            }
            let presenter = MacAgentPanePresenter()
            presenter.footRoom = chat.side.footRoom
            let whole = try #require(MetalTranscriptNSView(presenter: presenter))
            whole.setFrameSize(chat.side.view.frame.size)
            whole.surface.document.clock = { now }
            whole.setItems(list.whole.items)
            let drawn = chat.document, fresh = whole.surface.document
            #expect(drawn.blockCount == fresh.blockCount, "post \(step)")
            for index in 0..<min(drawn.blockCount, fresh.blockCount) {
                let a = drawn.laidBlock(index).block, b = fresh.laidBlock(index).block
                #expect(a.text == b.text && a.height == b.height && a.controls.map(\.action) == b.controls.map(\.action), "post \(step), block \(index)")
            }
        }
        #expect(kinds == ["splice", "md", "code"])
        let rows = try #require(stream["rows"] as? [[String: Any]])
        #expect(list.rows.map(\.id) == rows.compactMap { $0["id"] as? String })
    }

    // MARK: The reader's presses

    /// A chip's press is the page's own action, given back as it was; so is a table's and a message's Copy.
    @Test(.timeLimit(.minutes(1)))
    func aPressGoesBackToThePageAsItWroteIt() async throws {
        let chat = try Replay(nil)
        let path: [String: Any] = ["t": "north.md", "chip": "path", "icon": "file", "path": "/garden/north.md", "press": "path:12:/garden/north.md"]
        let table: [String: Any] = ["b": "t", "head": ["Bed"], "rows": [["north"]]]
        var body = Self.reply("message", [Self.paragraph("Water early.")])
        body["k"] = "body"
        let words: [Any] = ["Open ", path, "."]
        let rows = [Self.reply("chip", [Self.paragraph(words)]), Self.reply("table", [Self.paragraph("Beds:"), table]), body, Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        #expect(try await chat.press("Open ", "press:path:12:/garden/north.md") == ["id": "chip", "action": "path:12:/garden/north.md"])
        #expect(try await chat.press("Beds:", "block:1:copy") == ["id": "table", "action": "block:1:copy"])
        #expect(try await chat.press("Water", "copy-message") == ["id": "message", "action": "copy"])
    }

    /// The page copies: once the clipboard took the words it says so, and the button that asked has a check, in the page's words.
    /// Nothing does before that, nor for a press on another row's.
    @Test(.timeLimit(.minutes(1)))
    func aCopyThatWentThroughIsShownOnItsButton() async throws {
        let chat = try Replay(nil), table: [String: Any] = ["b": "t", "head": ["Bed"], "rows": [["north"]]]
        let rows = ["one", "two"].map { Self.reply($0, [Self.paragraph("Beds \($0):"), table]) } + [Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        #expect(try await chat.press("Beds one:", "block:1:copy") == ["id": "one", "action": "block:1:copy"])
        #expect(chat.done().isEmpty)
        await chat.copied("two", "block:1:copy", "Copié")
        #expect(chat.done().isEmpty)
        await chat.copied("one", "block:1:copy", "Copié")
        #expect(chat.done() == ["one: Copié"])
    }

    /// The page asks where a file is only for replies the reader comes near: it is told once of each, when it is within a
    /// screen of the view.
    @Test(.timeLimit(.minutes(1)))
    func thePageIsToldOnceWhichWaitingRowsAreNear() async throws {
        let chat = try Replay(nil), far = Array(repeating: "A long walk past the beds.", count: 40).joined(separator: "\n")
        let button: [String: Any] = ["t": "north.md", "chip": "path", "press": "path::north.md"]
        func waiting(_ id: String, _ words: String) -> [String: Any] { Self.reply(id, [Self.paragraph([words, button] as [Any])], asks: true) }
        var rows = [waiting("first", "One ")]
        for index in 0..<6 { rows.append(Self.reply("far-\(index)", [Self.paragraph(far)])) }
        rows += [waiting("last", "Two "), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        chat.side.view.surface.onFrame?()
        chat.side.view.surface.onFrame?()
        _ = try await chat.press("Two ", "press:path::north.md")
        #expect(chat.near == ["last"])
        chat.side.view.surface.setOffset(0, byReader: true)
        chat.side.view.surface.onFrame?()
        chat.side.view.surface.onFrame?()
        _ = try await chat.press("One ", "press:path::north.md")
        #expect(chat.near == ["last", "first"])
    }

    /// Wrap lines stays with its card while the reply changes over it.
    @Test(.timeLimit(.minutes(1)))
    func wrapLinesStaysWithItsCardWhenBlocksComeOverIt() async throws {
        let wide = "let beds = [" + String(repeating: "\"north\", ", count: 30) + "]"
        func card(_ code: String) -> [String: Any] { ["b": "c", "lang": "swift", "label": "Swift", "wrap": false, "code": code] }
        let chat = try Replay(nil)
        let reply = Self.reply("reply", [Self.paragraph("First."), card(wide), card(wide + "\ndone")])
        try await chat.takes(Reader.whole([reply, Reader.end], session: chat.session, list: 1))
        #expect(Reader.scrolls(chat) == [true, true])
        chat.side.view.onControl?("reply", "wrap:2")
        while Reader.scrolls(chat) == [true, true] { await chat.drawn() }
        #expect(Reader.scrolls(chat) == [true, false])
        let list: [String: Any] = ["b": "l", "items": [["i": "north"], ["i": "south"]]]
        let more: [String: Any] = ["op": "md", "at": 0, "id": "reply", "from": 0, "to": 1, "md": [Self.paragraph("First."), list]]
        try await chat.takes(AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 2, "ops": [more]]))
        #expect(chat.lines.first?.contains("south") == true)
        #expect(Reader.scrolls(chat) == [true, false])
    }
}
#endif

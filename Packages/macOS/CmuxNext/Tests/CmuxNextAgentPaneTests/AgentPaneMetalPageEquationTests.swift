import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The equations near the reader are typeset by the page and drawn from its measures (``AgentPaneMetalPageEquations``). Up to
/// 6a9900de their TeX was drawn.
@Suite("Metal transcript, equations from the page", .serialized)
@MainActor
struct AgentPaneMetalPageEquationTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Reader = AgentPaneMetalPageReaderTests
    typealias Markdown = AgentPaneMetalPageMarkdownTests

    /// TeX no other test has.
    private static func tex(_ name: String) -> String { name + UUID().uuidString }

    private static func words(_ tex: String) -> [String: Any] { Markdown.paragraph(["So ", ["t": tex, "tex": tex], " is it."] as [Any]) }

    /// The page's answer for `tex`: 140 wide in text 14 large.
    private static func answer(_ tex: String, block: Bool = false) -> [String: Any] {
        let ink: [String: Any] = ["r": [[0, -500, 10000, 40]]]
        var answer: [String: Any] = ["tex": tex, "w": 10000, "up": 2000, "down": 1000, "ink": [ink]]
        if block { answer["block"] = true }
        return answer
    }

    /// Post `n` of list 1 of `count` rows, with `more`: `rows` in the place of the first ones when there are any.
    private static func post(_ chat: Replay, _ n: Int, count: Int, rows: [[String: Any]] = [], _ more: [String: Any]) throws -> String {
        let ops: [[String: Any]] = rows.isEmpty ? [] : [["op": "splice", "at": 0, "remove": rows.count, "rows": rows]]
        return try AgentPaneMetalStreamReplay.frame(more.merging(["s": chat.session, "g": 1, "n": n, "count": count, "ops": ops]) { mine, _ in mine })
    }

    /// The equations typeset in `chat`, by their TeX.
    private static func drawn(_ chat: Replay) -> [String] {
        let document = chat.document
        return (0 ..< document.blockCount).flatMap { index in
            let block = document.laidBlock(index).block
            return block.equations.ranges.map { (block.text as NSString).substring(with: $0) }
        }
    }

    private static func wanted(_ chat: Replay) -> [Equation] {
        AgentPaneMetalPageEquations.wanted(chat.side.view.surface.viewport, 0 ... chat.document.blockCount - 1, 0)
    }

    /// The page is asked for the equations within a screen of the reader, and for the rest once they come near them.
    @Test(.timeLimit(.minutes(1)))
    func thePageIsAskedForTheEquationsNearTheReader() async throws {
        let chat = try Replay(nil), far = Array(repeating: "A long walk past the beds.", count: 40).joined(separator: "\n")
        let first = Self.tex("first"), last = Self.tex("last"), cell = Self.tex("cell"), end = Self.tex("end")
        var rows = [Markdown.reply("first", [Self.words(first)])]
        for index in 0 ..< 6 { rows.append(Markdown.reply("far-\(index)", [Markdown.paragraph(far)])) }
        let cells: [Any] = ["South", [["t": cell, "tex": cell]]], table: [String: Any] = ["b": "t", "rows": [cells]]
        rows += [Markdown.reply("last", [Self.words(last), table, ["b": "m", "tex": end]]), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        chat.side.view.surface.onFrame?()
        #expect(Set(try await chat.equationAsk()) == ["$\(last)$", "$\(cell)$", "$$\(end)$$"])
        chat.side.view.surface.setOffset(0, byReader: true)
        chat.side.view.surface.onFrame?()
        #expect(try await chat.equationAsk() == ["$\(first)$"])
    }

    /// An answer is drawn where its source stood. One that cannot be typeset stays source, and is not asked for again. A chat
    /// opened again, and an equation that comes with its row, are drawn at once.
    @Test(.timeLimit(.minutes(1)))
    func anAnswerIsDrawnInPlaceOfTheSource() async throws {
        let chat = try Replay(nil), sum = Self.tex("sum"), broken = Self.tex("broken"), new = Self.tex("new")
        let rows = [Markdown.reply("reply", [Self.words(sum), Self.words(broken), ["b": "m", "tex": sum]]), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        #expect(Self.drawn(chat).isEmpty && Self.wanted(chat).count == 3)
        // One among words and one on a line of its own are two.
        try await chat.takes(Self.post(chat, 1, count: 2, ["math": [Self.answer(sum), ["tex": broken]]]))
        #expect(Self.drawn(chat) == [sum] && Self.wanted(chat) == [Equation(sum, block: true)])
        try await chat.takes(Self.post(chat, 2, count: 2, ["math": [Self.answer(sum, block: true)]]))
        #expect(Self.drawn(chat) == [sum, sum] && Self.wanted(chat).isEmpty)

        let again = try Replay(nil)
        try await again.takes(Reader.whole(rows, session: again.session, list: 1))
        #expect(Self.drawn(again) == [sum, sum] && Self.wanted(again).isEmpty)
        let row = Markdown.reply("reply", [Self.words(new)])
        try await again.takes(Self.post(again, 1, count: 2, rows: [row], ["math": [Self.answer(new)]]))
        #expect(Self.drawn(again) == [new])
    }

    /// A launch has the equations of the rows it kept before any page runs.
    @Test(.timeLimit(.minutes(1)))
    func aLaunchHasThoseOfItsRows() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-equations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let sum = Self.tex("sum"), other = Self.tex("other"), session = "page-equations-\(UUID().uuidString)"
        let post = try Reader.whole([Markdown.reply("reply", [Self.words(sum)]), Reader.end], session: session, list: 1)
        var list = AgentPaneMetalPageList()
        _ = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8)))
        let before = AgentPaneMetalPageEquations()
        let answers = try JSONSerialization.data(withJSONObject: [Self.answer(sum), Self.answer(other)])
        before.take(try JSONDecoder().decode([MacPageEquation].self, from: answers), fonts: [])
        let file = try #require(AgentPaneMetalRowSnapshots.encoded(list.rows, session: session, equations: before))
        try file.write(to: state.appending(path: "kept.json"))

        let launch = AgentPaneMetalRowSnapshots()
        await launch.start(state).value
        let kept = launch.equations.layouts
        #expect(Set(kept.keys) == [Equation(sum)] && kept[Equation(sum)]?.width == 10)
    }
}
#endif

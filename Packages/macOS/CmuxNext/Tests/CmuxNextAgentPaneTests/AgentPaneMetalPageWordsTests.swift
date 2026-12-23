import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// Every kind of row the page sends draws its words: a turn of every common call (read, searched, run, failed, edited,
/// written, fetched, an MCP server's), each line of it opened in turn; the rows of an opened run say whose they are.
@Suite("Metal transcript, the page's words", .serialized)
@MainActor
struct AgentPaneMetalPageWordsTests {
    typealias Replay = AgentPaneMetalPageReplay

    @Test(.timeLimit(.minutes(1)))
    func everyRowThePageSendsDrawsItsWords() async throws {
        let chat = try Replay("workshop", size: NSSize(width: 1_200, height: 800))
        var list = AgentPaneMetalPageList()
        var wrong: [String] = [], boxed: Set<String> = []
        for step in chat.steps {
            try await chat.play(step.label)
            for post in step.posts { _ = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8))) }
            let drawn = Dictionary(chat.rows.map { ($0.item.id, $0) }, uniquingKeysWith: { first, _ in first })
            for row in list.rows where row.k != .end {
                // What VoiceOver says of it: its text, its buttons, and what neither has.
                let kind = (drawn[row.id]?.item).flatMap(chat.document.presenter.accessibilityKind)
                let shown = Self.packed((drawn[row.id]?.text ?? "") + (drawn[row.id]?.controls.map(\.label).joined() ?? "") + (kind ?? ""))
                let missing = Self.words(row).filter { !shown.contains(Self.packed($0)) }
                let runs = row.run ?? []
                if let item = drawn[row.id]?.item, MacAgentPaneMarks.runs(item) != runs { wrong.append("\(step.label): \(row.id) is not in \(runs)") }
                boxed.formUnion(runs)
                // A message's code cards have their own, each named by its fence.
                let wraps = drawn[row.id]?.controls.contains { $0.action == "wrap" || $0.action == "wrap-diff" } == true
                if wraps != (row.wrap != nil) { wrong.append("\(step.label): \(row.k) \(row.id) \(wraps ? "has" : "lacks") Wrap lines") }
                if !missing.isEmpty { wrong.append("\(step.label): \(row.k) \(row.id) lacks \(missing) in \(drawn[row.id]?.text ?? "nothing")") }
            }
            // In the page's order, one under the other.
            let order = list.rows.map(\.id).filter { drawn[$0] != nil }
            #expect(chat.rows.map(\.item.id) == order, "\(step.label)")
        }
        #expect(!boxed.isEmpty, "no run was opened")
        #expect(wrong.isEmpty, "\(wrong.prefix(12).joined(separator: "\n"))")
    }

    /// An opened call's arguments and output, as the page sends them: each row of its own under the line, 2 below it, and
    /// the page's Copy on the output.
    @Test(.timeLimit(.minutes(1)))
    func anOpenedCallShowsWhatItWasAskedAndWhatCameBack() async throws {
        let chat = try Replay(nil), plan: [[String: Any]] = [["b": "h", "n": 2, "i": "Goal"], ["b": "p", "i": "Water the beds."]]
        let rows: [[String: Any]] = [
            ["id": "call", "v": 1, "k": "line", "label": "Create issue", "icon": "tool.group", "toggle": "toggle", "open": true],
            ["id": "call:in:title", "v": 1, "k": "field", "head": "Input", "label": "title", "text": "Dry beds", "look": "prose", "more": true],
            ["id": "call:in:plan", "v": 1, "k": "field", "label": "plan", "md": plan, "look": "markdown", "joins": true],
            ["id": "call:out", "v": 1, "k": "result", "head": "Output", "text": "GARDEN-12", "wrap": true,
             "buttons": [["id": "copy", "label": "Copy output", "icon": "action.copy"]]],
            ["id": "next", "v": 1, "k": "line", "label": "Read", "icon": "tool.read"], AgentPaneMetalPageReaderTests.end,
        ]
        try await chat.takes(AgentPaneMetalPageReaderTests.whole(rows, session: chat.session, list: 1))
        let drawn = chat.rows
        #expect(drawn.map(\.item.id) == ["call", "call:in:title", "call:in:plan", "call:out", "next"])
        #expect(drawn[1].text == "title\nDry beds" && drawn[2].text == "plan\nGoal\nWater the beds." && drawn[3].text == "Output\nGARDEN-12", "\(drawn.map(\.text))")
        // The chat's 32, the call's line and 4 under it; then 2, the heading, and the first argument.
        #expect(drawn[1].top == 68 && drawn[2].top - drawn[1].top == 2 + 28 + 52)
        #expect(try await chat.press("Output", "copy") == ["id": "call:out", "action": "copy"])
    }

    /// What a row says, a piece at a time: its patch's lines without their marks, its Markdown without its own.
    private static func words(_ row: AgentPaneMetalPageRow) -> [String] {
        var words = [row.date, row.label, row.word, row.clock?.before].compactMap(\.self) + (row.counts ?? [])
        if row.k == .footer { words += (row.buttons ?? []).filter { $0.icon == nil }.map(\.label) }
        if [.prompt, .text, .field, .result].contains(row.k) || row.open == true, let text = row.text {
            let lines = text.split(separator: "\n").map(String.init)
            words += row.k == .diff
                ? lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") || $0.hasPrefix("-") && !$0.hasPrefix("---") }.map { String($0.dropFirst()) }
                : lines
        }
        return words
    }

    private static func packed(_ text: String) -> String { text.filter { !$0.isWhitespace } }
}
#endif

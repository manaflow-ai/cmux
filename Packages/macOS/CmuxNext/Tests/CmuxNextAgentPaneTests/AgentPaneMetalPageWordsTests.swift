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
                let shown = Self.packed((drawn[row.id]?.text ?? "") + (drawn[row.id]?.controls.map(\.label).joined() ?? ""))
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

    /// What a row says, a piece at a time: its patch's lines without their marks, its Markdown without its own.
    private static func words(_ row: AgentPaneMetalPageRow) -> [String] {
        var words = [row.date, row.label, row.word, row.clock?.before].compactMap(\.self) + (row.counts ?? [])
        if row.k == .footer { words += (row.buttons ?? []).filter { $0.icon == nil }.map(\.label) }
        if row.k == .prompt || row.k == .text || row.open == true, let text = row.text {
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

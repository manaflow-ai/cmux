import AppKit
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The rows a chat's page last drew are kept (``AgentPaneMetalRowSnapshots``), so its next opening draws them in its first
/// frame and the page's own rows take their place with nothing moving.
@Suite("Metal transcript, kept page rows", .serialized)
@MainActor
struct AgentPaneMetalPageLaunchTests {
    typealias Replay = AgentPaneMetalPageReplay

    /// A cold launch: the first layout pass draws the kept rows, with no cover and no main-queue turn; the page's first,
    /// empty list changes nothing; and its rows come in at the same places, the reader where they were.
    @Test(.timeLimit(.minutes(1)))
    func aLaunchDrawsTheKeptRowsThenThePagesWithNothingMoving() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        // The last run's rows of the chat, part way through a turn, as its quit left them on disk.
        let session = "page-launch-\(UUID().uuidString)"
        let posts = try Replay.steps("running", session: session)[0].posts
        var list = AgentPaneMetalPageList()
        for post in posts { _ = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8))) }
        let base = try #require(list.rows.compactMap(\.clock).first?.base)
        let file = try #require(AgentPaneMetalRowSnapshots.encoded(list.rows, session: session, now: base + 13_200))
        try file.write(to: state.appending(path: "kept.json"))
        await AgentPaneTailCache.shared.metalRows.start(state).value

        let size = NSSize(width: 800, height: 260)
        let chat = try Replay("running", session: session, size: size)
        let kept = chat.rows, side = chat.side
        #expect(kept.map(\.words) == ["Tidy the garden shed list.", "Working for 13s", "I'll look at the list first.", kept.last?.words],
                "\(kept.map(\.words))")
        #expect(side.cover.isHidden, "the half was covered: \(side.steps)")
        #expect(side.placeHow == "end")
        // The time it stopped at stays: the app was not there to count.
        chat.now = base + 7_200_000
        #expect(chat.lines == kept.map(\.words))
        /// Where the view stands, of what.
        func stands() -> [Double] {
            let viewport = side.view.surface.viewport
            viewport.contentChanged() // ``AgentPaneMetalPageReplay/rows`` laid rows out without it, which nothing in the app does
            _ = viewport.frame()
            return [viewport.offset, viewport.height, chat.document.totalHeight] + chat.document.items.indices.map { chat.document.top(of: chat.document.firstBlock(ofItem: $0)) }
        }
        let before = stands()

        // The page loads: an empty list, then the chat.
        chat.now = base + 13_200
        let empty: [String: Any] = ["s": session, "g": 90, "n": 0, "count": 0, "ops": [Any]()]
        try await chat.takes(AgentPaneMetalStreamReplay.frame(empty))
        #expect(chat.lines == kept.map(\.words), "an empty page took the kept rows away")
        try await chat.play("running")
        let rows = chat.rows
        #expect(rows.map(\.item.id) == kept.map(\.item.id))
        #expect(rows.map(\.words).prefix(3) == kept.map(\.words).prefix(3))
        #expect(zip(rows, kept).allSatisfy { abs($0.top - $1.top) < 0.5 }, "\(rows.map(\.top)) over \(kept.map(\.top))")
        let after = stands()
        #expect(abs(after[0] - before[0]) < 0.5, "offset, height, content and tops \(after) from \(before), end followed: \(side.view.surface.viewport.followsBottom)")
        #expect(side.cover.isHidden)
    }

    /// Switching back to a chat draws what its page last sent, from memory, in the pass that opens it. An incognito chat's
    /// rows are never kept.
    @Test(.timeLimit(.minutes(1)))
    func aChatOpenedAgainDrawsWhatItsPageLastSent() async throws {
        let first = try Replay("stopped")
        for step in first.steps { try await first.play(step.label) }
        let again = try Replay("stopped", session: first.session)
        await again.side.rows.opening?.value
        await again.drawn()
        #expect(again.lines == first.lines)

        let hidden = try Replay("stopped", incognito: true)
        for step in hidden.steps { try await hidden.play(step.label) }
        #expect(hidden.lines == first.lines)
        let kept = await AgentPaneTailCache.shared.metalRows.rows(for: hidden.session)
        #expect(kept == nil)
    }

    /// A post that does not follow the last one is answered with a request for the whole list, and the list drawn stays.
    @Test(.timeLimit(.minutes(1)))
    func aPostOutOfOrderAsksForTheWholeList() async throws {
        let chat = try Replay("stopped")
        try await chat.play("streaming")
        let lines = chat.lines
        let last = try #require(try chat.step("stopped").posts.first)
        var late = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        late["n"] = 5
        let lost = await chat.post(try AgentPaneMetalStreamReplay.frame(late))
        #expect(lost == true)
        await chat.drawn()
        #expect(chat.lines == lines)
        // The page answers with the list whole, under a new number.
        let whole = try Replay.steps("stopped", session: chat.session)
        for (at, post) in (whole[0].posts + whole[1].posts).enumerated() {
            var batch = try #require(try JSONSerialization.jsonObject(with: Data(post.utf8)) as? [String: Any])
            batch["g"] = 2
            batch["n"] = at
            try await chat.takes(AgentPaneMetalStreamReplay.frame(batch))
        }
        #expect(chat.lines == ["Write the garden guide.", "The guide has two parts. The first covers the", "[Copy]"])
    }
}
#endif

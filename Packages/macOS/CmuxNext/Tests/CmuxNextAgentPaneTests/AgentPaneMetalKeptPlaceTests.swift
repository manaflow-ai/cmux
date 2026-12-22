import AppKit
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A chat read in Metal only reopens where its reader left it (verify on 5f1bf72: 6 of 6 relaunches opened mid-chat, on the
/// place React's hidden page opened at launches ago, whether the reader was at the end or 900 px up; and the first frame
/// showed a spot 129 px off the one it settled on).
@Suite("Metal transcript, the reader's kept place", .serialized)
@MainActor
struct AgentPaneMetalKeptPlaceTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static let tab = "tab-kept-place"

    /// A reply many screens long whose blocks' heights are hard to guess: wrapped words, a table, code, a list.
    static let guide: String = (1 ... 12).map { n in
        """
        ## Part \(n)

        \(String(repeating: "Sow the early rows once the soil is warm and keep the mulch loose. ", count: 2 + n % 5))

        | Bed | Litres a day | Notes |
        | --- | --- | --- |
        | Row \(n) | \(4 * n) | \(String(repeating: "shade it after noon ", count: 6)) |

        ```python
        def litres(bed):
            return \(n) * bed
        ```

        - Water early
        - Weed on part \(n) days
        """
    }.joined(separator: "\n\n")

    /// Three turns; the last one's reply (`a14`) is the guide.
    static func events(_ session: String) -> [[String: Any]] {
        var events = [1, 6, 11].flatMap(AgentPaneMetalPlaceTests.turn)
        events[0]["sessionId"] = session
        let update: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": guide]]
        events[13]["msg"] = ["params": ["update": update] as [String: Any]]
        return events
    }

    /// One launch of the app: the chat's kept tail read as a launch reads it, and a pane for its tab, given `wake`, not laid
    /// out yet.
    static func launch(_ session: String, tails: URL, wake: AgentPaneWakeState?,
                       picks: AgentPaneMetalPicks = AgentPaneMetalPicks()) async throws -> (AgentPaneView, AgentPaneMetalSide) {
        await AgentPaneTailCache.shared.metalLaunch.start(tails).value
        let model = AgentPaneModel(host: NoHost(), sessionId: session)
        model.tabKey = { tab }
        model.pendingWake = wake
        let page = try #require(AgentPageTestRoot.page)
        let pane = try #require(AgentPaneView(model: model, source: .bundled(page)))
        let side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
        side.on = true
        side.picks = picks
        return (pane, side)
    }

    /// What the reader sees at the top of the Metal view: the first block's words and where it starts.
    static func top(_ side: AgentPaneMetalSide) throws -> (text: String, y: Double) {
        let block = try #require(side.view.surface.viewport.frame().blocks.first)
        return (block.block.text, block.y)
    }

    /// The reader scrolls by `delta`, and the frame after draws.
    static func scroll(_ side: AgentPaneMetalSide, by delta: Double) {
        side.view.surface.scroll(by: delta)
        _ = side.view.surface.viewport.frame()
        side.view.surface.onFrame?()
    }

    /// The pane's page answers a quit's ask with the place it opened at: its transcript is hidden, so it never moved.
    static func quit(_ pane: AgentPaneView, page: AgentPaneScrollAnchor) async throws -> AgentPaneWakeState {
        let deadline = ContinuousClock.now + .seconds(20)
        while (try? await pane.callPageScript("return !!document.querySelector('textarea');")) as? Bool != true {
            try #require(ContinuousClock.now < deadline, "the test page did not load")
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await pane.callPageScript("""
        window.cmuxAcpmuxActions = { 'pane.wakeState': async () => ({ scrollAnchor: { rowId, offset, seq } }) };
        return true;
        """, arguments: ["rowId": page.rowId, "offset": page.offset, "seq": page.seq ?? 1])
        return try #require(await AgentPaneWakeState.quitting(pane, limit: .seconds(10)))
    }

    @Test(.timeLimit(.minutes(2)))
    func aChatReadInMetalOnlyReopensWhereItsReaderLeftIt() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-kept-place-\(UUID().uuidString)")
        let tails = state.appending(path: AgentPaneTailCache.directoryName)
        try FileManager.default.createDirectory(at: tails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "kept-place-\(UUID().uuidString)"
        let tail: [String: Any] = ["events": Self.events(session), "summary": ["harness": "claude"]]
        try JSONSerialization.data(withJSONObject: tail).write(to: tails.appending(path: "kept.json"))

        // An older launch kept the second prompt: the page opens there, hidden, and says so whenever it is asked.
        let stale = AgentPaneScrollAnchor(rowId: "user-6", offset: 0, seq: 6)
        let previous = AgentPaneScrollAnchors.shared
        let anchors = AgentPaneScrollAnchors(directory: state, files: AgentPaneStateFiles())
        anchors.remember(stale, for: session, tab: Self.tab)
        AgentPaneScrollAnchors.shared = anchors
        defer { AgentPaneScrollAnchors.shared = previous }
        let picks = AgentPaneMetalSoloTests.picks(AgentPaneMetalSoloTests.store(file: state.appending(path: "tunables.json")))
        #expect(picks.layout == .metalOnly)
        func layOut(_ pane: AgentPaneView, height: CGFloat = 600) {
            _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: height))
        }
        /// The page reports its place, as it does a moment after it opens.
        func pageReports() {
            let reply = AgentPaneBridge.chatPlaceReply(for: [
                "method": "chat.scrollAnchor",
                "params": ["sessionId": session, "rowId": stale.rowId, "offset": stale.offset, "seq": 6] as [String: Any],
            ] as [String: Any], tab: Self.tab)
            #expect(reply != nil)
        }

        // The first launch opens on the kept prompt; the reader reads to the end, and quits there.
        let (first, firstSide) = try await Self.launch(session, tails: tails, wake: nil, picks: picks)
        layOut(first)
        #expect(firstSide.placeHow == "row")
        firstSide.view.surface.onFrame?()
        Self.scroll(firstSide, by: 1_000_000)
        #expect(firstSide.view.surface.viewport.isAtBottom)
        pageReports()
        #expect(anchors.anchor(for: session, tab: Self.tab) == nil, "the chat's kept place is the hidden page's")
        let atEnd = try await Self.quit(first, page: stale)
        #expect(atEnd.place == .some(nil), "the quit kept the hidden page's place: \(String(describing: atEnd.scrollAnchor))")

        // The next one opens at the end. The reader goes up into the long reply, and quits there.
        let (second, secondSide) = try await Self.launch(session, tails: tails, wake: atEnd, picks: picks)
        layOut(second)
        #expect(secondSide.placeHow == "end")
        #expect(secondSide.view.surface.viewport.isAtBottom)
        secondSide.view.surface.onFrame?()
        Self.scroll(secondSide, by: -900)
        let left = try Self.top(secondSide)
        pageReports()
        let up = try await Self.quit(second, page: stale)
        #expect(up.scrollAnchor?.rowId == "assistant-14")

        // The one after opens on the same line at the same height, at the first size and at the one the window settles at.
        let (third, thirdSide) = try await Self.launch(session, tails: tails, wake: up, picks: picks)
        layOut(third, height: 640)
        #expect(thirdSide.placeHow == "row")
        for height in [640.0, 600] {
            layOut(third, height: height)
            let now = try Self.top(thirdSide)
            #expect(now.text == left.text, "at \(height) the chat opened on \(now.text)")
            #expect(abs(now.y - left.y) < 0.5, "at \(height) it opened \(now.y - left.y) px off")
        }
    }

    /// A kept place deep in a long reply is right in the first frame: the chat does not move once the rows above it are laid
    /// out and the window settles.
    @Test func aPlaceInsideALongReplyIsTheSameSpotInTheFirstFrameAndAfter() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-kept-deep-\(UUID().uuidString)")
        let tails = state.appending(path: AgentPaneTailCache.directoryName)
        try FileManager.default.createDirectory(at: tails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "kept-deep-\(UUID().uuidString)"
        let tail: [String: Any] = ["events": Self.events(session), "summary": ["harness": "claude"]]
        try JSONSerialization.data(withJSONObject: tail).write(to: tails.appending(path: "kept.json"))
        let wake = AgentPaneWakeState(scrollAnchor: AgentPaneScrollAnchor(rowId: "assistant-14", offset: 1500, seq: 14))
        let (pane, side) = try await Self.launch(session, tails: tails, wake: wake)
        _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 600))
        #expect(side.placeHow == "row")
        let first = try Self.top(side)
        // The background lays the rest out, as it does within the first second; then the window settles.
        let document = side.view.surface.document
        for block in 0 ..< document.blockCount { _ = document.laidBlock(block) }
        _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 560))
        let after = try Self.top(side)
        #expect(after.text == first.text)
        #expect(abs(after.y - first.y) < 0.5, "the chat moved \(after.y - first.y) px after its first frame")
    }
}
#endif

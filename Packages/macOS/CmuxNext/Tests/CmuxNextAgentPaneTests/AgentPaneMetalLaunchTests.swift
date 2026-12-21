import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A cold launch's chat shows its kept rows on the Metal half in the layout pass that first places it, as the React
/// half shows its saved picture, never under a cover while the main queue is busy with the launch (verify on 627660d:
/// covered 207/224/288 ms after the window showed, with the tail read in under a millisecond; the reset waited for a
/// main-queue turn).
@Suite("Metal transcript cold launch")
@MainActor
struct AgentPaneMetalLaunchTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test(.timeLimit(.minutes(1)))
    func aChatsFirstLayoutAfterALaunchDrawsItsKeptRowsInThatPass() async throws {
        // The last quit's tail of one chat, in the state folder's tails, as the tail disk writes it.
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-launch-\(UUID().uuidString)")
        let tails = state.appending(path: AgentPaneTailCache.directoryName)
        try FileManager.default.createDirectory(at: tails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "launch-\(UUID().uuidString)"
        let tail: [String: Any] = ["events": [["sessionId": session, "seq": 1, "dir": "mux", "kind": "user_message",
                                               "at": 1000.0, "msg": ["text": "Hello from the last launch"]]],
                                   "summary": ["harness": "claude"]]
        try JSONSerialization.data(withJSONObject: tail).write(to: tails.appending(path: "kept.json"))

        // The launch reads it before any window: its rows are made off the main thread.
        await AgentPaneTailCache.shared.metalLaunch.start(tails).value

        let file = try #require(AgentPageTestRoot.page)
        let pane = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: session), source: .bundled(file)))
        pane.evaluateScript = { _ in }
        let side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
        side.on = true
        // The pane's first layout: the page takes the left half, and in this same pass, with no main-queue turn, the
        // Metal half holds the chat's rows with its place decided (no kept place here: the bottom), so it is uncovered.
        let page = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 600))
        #expect(page.width == 400)
        let texts = side.view.surface.document.items.map { String(decoding: $0.text, as: UTF8.self) }
        #expect(texts.first == "Hello from the last launch")
        #expect(side.placeHow == "end")
        #expect(side.steps.contains { $0.hasPrefix("tail launch (made ") }, "the rows were not ready before the seed")
        // Taken once: a later seed of the chat reads its tail as before.
        #expect(AgentPaneTailCache.shared.metalLaunch.take(session) == nil)
    }
}
#endif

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

    /// A chat the reader left on a turn's fold reopens on that fold, as React's page does, when the launch's first
    /// layout pass places the half at a size the window changes before it settles. Decided at a height taller than the
    /// chat, the place clamped to the top and stayed there once the half shrank (verify cc23b5d: Metal at offset 0 of
    /// 900 with its first prompt on top, React at the kept `worked-user-41` by the end).
    @Test(.timeLimit(.minutes(1)))
    func aKeptPlaceDecidedInALaunchsFirstPassHoldsAtTheSizeTheWindowSettlesAt() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-launch-place-\(UUID().uuidString)")
        let tails = state.appending(path: AgentPaneTailCache.directoryName)
        try FileManager.default.createDirectory(at: tails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "launch-place-\(UUID().uuidString)"
        var events = [1, 6, 11, 16, 21, 26].flatMap(AgentPaneMetalPlaceTests.turn)
        events[0]["sessionId"] = session
        let tail: [String: Any] = ["events": events, "summary": ["harness": "claude"]]
        try JSONSerialization.data(withJSONObject: tail).write(to: tails.appending(path: "kept.json"))
        await AgentPaneTailCache.shared.metalLaunch.start(tails).value

        // The reader left the chat on the third turn's fold (React's row for it), at its top.
        let previous = AgentPaneScrollAnchors.shared
        let anchors = AgentPaneScrollAnchors(directory: state, files: AgentPaneStateFiles())
        anchors.remember(AgentPaneScrollAnchor(rowId: "worked-user-11", offset: 0, seq: 11), for: session)
        AgentPaneScrollAnchors.shared = anchors
        defer { AgentPaneScrollAnchors.shared = previous }

        let file = try #require(AgentPageTestRoot.page)
        let pane = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: session), source: .bundled(file)))
        pane.evaluateScript = { _ in }
        let side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
        side.on = true
        // The first pass, taller than the whole chat: the place is decided by its row, and can only sit at the top.
        _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 4000))
        #expect(side.placeHow == "row")
        // The window settles: the half shrinks to a few rows.
        _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 300))
        let viewport = side.view.surface.viewport, document = side.view.surface.document
        let prompt = try #require(document.items.firstIndex { $0.id == "u11" })
        let fold = try #require(document.items.indices.first { $0 > prompt && document.items[$0].id.hasPrefix("fold-") })
        let top = document.top(of: document.firstBlock(ofItem: fold))
        #expect(viewport.maxOffset > top, "the chat is longer than the half under its fold")
        #expect(abs(viewport.offset - top) < 0.5, "the half opened at \(viewport.offset), the kept fold is at \(top)")
        #expect(document.items[Int(document.blocks[viewport.anchorBlock].item)].id == document.items[fold].id)

        // Once the reader scrolls, a new size keeps their own place instead.
        side.view.surface.scroll(by: 40)
        let read = viewport.offset
        _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 320))
        #expect(abs(viewport.offset - read) < 0.5)
    }

    /// A tab open at the last quit opens where its wake state left it, as React's page does (it takes the wake's place
    /// over the chat's kept one, and writes it over the kept one after the half read it): left at its latest message,
    /// Metal opens at the end even when an older kept place names a row (verify cc23b5d: `seed worked-user-41` on
    /// Metal, React by the end). A wake that names a row opens on that row.
    @Test(.timeLimit(.minutes(1)))
    func aTabOpensWhereItsWakeStateLeftTheReaderOverAnOlderKeptPlace() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-launch-wake-\(UUID().uuidString)")
        let tails = state.appending(path: AgentPaneTailCache.directoryName)
        try FileManager.default.createDirectory(at: tails, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let previous = AgentPaneScrollAnchors.shared
        defer { AgentPaneScrollAnchors.shared = previous }
        let file = try #require(AgentPageTestRoot.page)
        for (wake, how) in [(AgentPaneWakeState(atLatest: true), "end"),
                            (AgentPaneWakeState(scrollAnchor: AgentPaneScrollAnchor(rowId: "user-16", offset: 0, seq: 16)), "row")] {
            let session = "launch-wake-\(UUID().uuidString)"
            var events = [1, 6, 11, 16, 21, 26].flatMap(AgentPaneMetalPlaceTests.turn)
            events[0]["sessionId"] = session
            let tail: [String: Any] = ["events": events, "summary": ["harness": "claude"]]
            try JSONSerialization.data(withJSONObject: tail).write(to: tails.appending(path: "\(session).json"))
            await AgentPaneTailCache.shared.metalLaunch.start(tails).value
            // The kept place is an older one, on the second turn's fold.
            let anchors = AgentPaneScrollAnchors(directory: state, files: AgentPaneStateFiles())
            anchors.remember(AgentPaneScrollAnchor(rowId: "worked-user-6", offset: 0, seq: 6), for: session)
            AgentPaneScrollAnchors.shared = anchors

            let model = AgentPaneModel(host: NoHost(), sessionId: session)
            model.pendingWake = wake
            let pane = try #require(AgentPaneView(model: model, source: .bundled(file)))
            pane.evaluateScript = { _ in }
            let side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
            side.on = true
            _ = AgentPaneMetalSide.split(pane, NSRect(x: 0, y: 0, width: 800, height: 300))
            #expect(side.placeHow == how)
            let viewport = side.view.surface.viewport, document = side.view.surface.document
            let top = document.items[Int(document.blocks[viewport.anchorBlock].item)].id
            #expect(how == "end" ? viewport.isAtBottom : top == "u16", "\(how): the half opened on \(top)")
            try? FileManager.default.removeItem(at: tails.appending(path: "\(session).json"))
        }
    }
}
#endif

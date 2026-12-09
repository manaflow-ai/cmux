import Testing
@testable import CmuxNextAgentPane

/// Leo, 2026-11-27: "i also added that cool opening new tab it just preserves the composer look from before oh but then it just flickers afterwards it seems which defeats the purpose"
/// The first pane paint may still be the lazy New Tab screen's null fallback. Native reveal and
/// spare snapshot waiters must stay held until the screen itself has rendered.
@Suite(.serialized)
@MainActor
struct AgentPaneNewTabPaintTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            throw AgentPaneHostError.daemonStopped
        }
    }

    @Test func emptyLazyFramesNeverReleaseThePreservedComposer() async {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        var released = 0
        var reports = 0
        model.whenPainted { released += 1 }
        model.onPaintReport = { reports += 1 }

        for _ in 0..<3 {
            _ = await model.respond(to: AgentPaneRequest(body: [
                "method": "pane.painted", "params": ["newTabDrawn": false],
            ]))
        }
        #expect(!model.hasPainted)
        #expect(!model.pageReportedPaint)
        #expect(released == 0)
        #expect(reports == 0)

        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted", "params": ["newTabDrawn": true],
        ]))
        #expect(model.hasPainted)
        #expect(model.pageReportedPaint)
        #expect(released == 1)
        #expect(reports == 1)

        // An older asynchronous callback cannot regress the accepted frame or notify cover owners.
        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted", "params": ["newTabDrawn": false],
        ]))
        #expect(model.hasPainted)
        #expect(released == 1)
        #expect(reports == 1)
    }

    /// A parked New Tab page adopted for an existing chat: a paint report that names the New Tab screen was on its
    /// way when the chat took the page, and is not the chat's first paint. The count is of the times the chat's pane
    /// was told to show the page before the page drew the chat: 0. The first report without the name is the chat's.
    @Test func anAdoptedChatsFirstPaintIsNeverItsNewTabScreens() async throws {
        let model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        model.hasHandshake = true
        // The parked page drew its New Tab screen: that paint is the page's own.
        _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": true]]))
        #expect(model.hasPainted)

        try #require(model.adoptSpareSession("s-1"), "the page refused the chat: \(model.spareRefusal)")
        #expect(!model.hasPainted, "the New Tab page's paint counted as the chat's")
        var shown = 0
        var reports = 0
        model.whenPainted { shown += 1 }
        model.onPaintReport = { reports += 1 }
        for drawn in [true, false, true] {
            _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["newTabDrawn": drawn]]))
        }
        #expect(shown == 0, "a paint report of the New Tab screen showed the chat's pane \(shown) time(s)")
        #expect(reports == 0 && !model.hasPainted && !model.pageReportedPaint)

        // The page drew the chat: its report names no New Tab screen.
        _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(shown == 1 && reports == 1 && model.hasPainted)
        // The watch ended with it: what the chat's page reports from here counts as before.
        #expect(model.seedAdoptionPaint.phase == .none)
    }

    @Test func legacyPagesAndChatsKeepTheirPaintContract() async {
        for newTab in [AgentPaneNewTab(kind: .agent), nil] {
            let model = AgentPaneModel(host: NoHost(), newTab: newTab)
            _ = await model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
            #expect(model.hasPainted)
        }
    }
}

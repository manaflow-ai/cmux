import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A New Tab spare parked for the pool is no chat open (Leo, 2026-11-28: "anyways it mostly just doesnt load").
/// Every pane started its open record at its load, the pool's spares too, so a spare that had not drawn while
/// parked logged `chat-open not loaded in 10s ... last_step=connected` and never a late paint (the adopt that
/// took it started its own record): 9 of the 27 opens Leo's NIGHTLY read on 2026-11-30.
@Suite(.serialized)
@MainActor
struct AgentPaneSpareOpenTimingTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    private func pane() throws -> (AgentPaneView, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "spare-open-timing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "index.html")
        try Data("<html></html>".utf8).write(to: file)
        return (try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .engine(file.deletingLastPathComponent()))), directory)
    }

    @Test func aParkedSpareKeepsNoOpenRecordAndItsHandOutStartsOne() throws {
        let (view, directory) = try pane()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Reproduces the stall's count: the made page starts a record its 10 s timer reports unloaded.
        #expect(view.loadingView.openTiming?.kind == .cold)
        view.parkOpenTiming()
        #expect(view.loadingView.openTiming == nil, "a parked spare still times an open nobody made")
        view.handOutOpenTiming()
        #expect(view.loadingView.openTiming?.kind == .spare)
    }

    @Test func aPaintedSpareHandedOutStartsNoRecord() throws {
        let (view, directory) = try pane()
        defer { try? FileManager.default.removeItem(at: directory) }
        view.parkOpenTiming()
        view.model.markPainted()
        view.handOutOpenTiming()
        #expect(view.loadingView.openTiming == nil)
    }
}

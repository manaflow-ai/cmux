import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Peer-route approvals: the pane's notice when a peer of this Mac's daemon did not count this
/// Mac's allow (``AgentPaneView/showPeerApprovalsOff(_:)``). A new reason replaces the notice,
/// the same one keeps it, a later answer that counted (nil) removes it; Enroll this Mac hides it
/// once enrolled and says what failed otherwise; closing the pane takes it away.
@Suite(.serialized)
@MainActor
struct AgentPanePeerApprovalsNoticeTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func pane() throws -> (AgentPaneView, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "peer-notice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "index.html")
        try Data("<html><body></body></html>".utf8).write(to: file)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file)))
        return (view, directory)
    }

    /// Runs the main actor's queued work until `done` holds (the button's enroll task).
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<50 where !done() { await Task.yield() }
    }

    @Test func closingThePaneTakesTheNoticeAway() throws {
        let (view, directory) = try pane()
        defer { try? FileManager.default.removeItem(at: directory) }
        view.showPeerApprovalsOff(.onceOnly)
        #expect(view.remoteApprovalsNotice != nil)
        view.close()
        #expect(view.remoteApprovalsNotice == nil)
        #expect(view.peerApprovalsReason == nil)
    }

}

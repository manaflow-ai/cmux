import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Cloud home chat's first prompt waits for its GitHub login (``AgentPaneTransport/firstPromptHold``), at the relay
/// boundary: the handshake transfers the seed's hold without waiting on it, `session/new` goes at once, the first
/// `session/prompt` reaches acpmux only after the hold ends, and the hold is spent once so a second prompt never waits.
@Suite(.serialized)
@MainActor
struct AgentPaneFirstPromptHoldTests {
    @MainActor final class Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        private var open = false
        func wait() async { entered = true; if !open { await withCheckedContinuation { waiting = $0 } } }
        func release() { open = true; waiting?.resume(); waiting = nil }
    }

    private actor StubHost: AgentPaneHostProviding {
        let answer: AgentPaneHandshake
        init(_ answer: AgentPaneHandshake) { self.answer = answer }
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { answer }
    }

    @Test func theHandshakeHandsTheSeedsHoldToTheTransportWithoutWaitingOnIt() async throws {
        let gate = Gate()
        let (seed, handOff) = AgentPaneSeedSource.handingOffDraft(AgentPaneSeed(prompt: "fix the build")) { nil }
        seed.firstPromptHold = { await gate.wait() }
        handOff(true)
        let connection = AcpmuxConnection(url: try #require(URL(string: "ws://127.0.0.1:1/")), dashboardToken: "t", localAppToken: nil)
        let model = AgentPaneModel(host: StubHost(.acpmux(connection, sessionId: nil)), seed: seed)

        let reply = await AgentPaneHandshakeReply.reply(to: .ready, in: model)
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["prompt"] as? String == "fix the build")
        #expect(!gate.entered, "the handshake must not await firstPromptHold")
        #expect(seed.firstPromptHold == nil, "the handshake takes the hold from the seed once")
        #expect(model.transport.firstPromptHold != nil, "the transport receives the seed's hold")
        gate.release()
    }

    @Test func theFirstPromptGoesOnlyAfterTheHoldAndTheStartNeverWaits() async throws {
        let pane = try await AgentPaneSlowStartPromptTests.pane()
        defer { pane.server.stop(); try? FileManager.default.removeItem(atPath: pane.folder) }
        let gate = Gate()
        pane.transport.firstPromptHold = { await gate.wait() }

        // The chat starts while the login is still being carried.
        #expect(await AgentPaneSlowStartPromptTests.start(pane, id: 1) == nil)
        #expect(!gate.entered)

        let sending = Task { @MainActor in await pane.transport.send(connection: pane.id, frames: [AgentPaneSlowStartPromptTests.prompt(id: 2, promptId: "p-1")]) }
        let waitDeadline53 = ContinuousClock.now + .seconds(60)
        while !gate.entered, ContinuousClock.now < waitDeadline53 { await Task.yield() }
        if !gate.entered { Issue.record("timed out after 60 s waiting for: !gate.entered") }
        for _ in 0..<20 { await Task.yield() }
        #expect(pane.server.peers.first?.frames.contains { $0.contains("session/prompt") } != true, "the first prompt went before the login")

        gate.release()
        #expect(await sending.value == nil)
        _ = await pane.inbox.frame(containing: #""id":2"#)
        #expect(pane.server.peers.first?.frames.contains { $0.contains("session/prompt") } == true)
        #expect(pane.transport.firstPromptHold == nil, "the hold is spent once")

        // A later prompt never waits.
        #expect(await pane.transport.send(connection: pane.id, frames: [AgentPaneSlowStartPromptTests.prompt(id: 3, promptId: "p-2")]) == nil)
    }
}

import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A switch into a mode that still asks or refuses before acting needs no gesture at the relay, as
/// Plan and Default never did, so it never fails on a lost or spent gesture. Muse Code calls its asking modes
/// `onRequest`, `promptUnmatched` and `denyUnmatched`. They were missing from the host's list, so on
/// a New Tab "Allow all" → "Deny unmatched" came back "Couldn't switch to denyUnmatched: Click the
/// choice again to apply it." and the chat ran in Muse's default mode, and picking it again in the
/// running chat failed the same way (cmux#83981). Muse's `allowAll` runs every action without asking
/// and stays gated.
@Suite(.serialized)
@MainActor
struct AgentPaneAskingModeGestureTests {
    /// Sends `session/set_mode` to `mode` with no gesture, and optionally with a ticket that does not
    /// redeem. Returns the relay's refusal (nil when it sent the frame) and whether acpmux received it.
    private func setModeWithoutGesture(_ mode: String, ticket: String? = nil) async throws -> (AgentPaneTransportError?, Bool) {
        let server = AcpmuxStandInServer()
        try await server.start()
        defer { server.stop() }
        let inbox = AgentPaneRelayedAllowTests.PageInbox()
        let transport = AgentPaneTransport()
        transport.deliver = { event, done in inbox.deliver(event.frames); done() }
        transport.allowsFullAccess = { true }
        transport.sessions.add("s1")
        let id = try await transport.open(AcpmuxConnection(url: server.url, dashboardToken: "t", localAppToken: nil))
        #expect(await transport.send(connection: id, frames: [#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#]) == nil)
        let meta = ticket.map { #","_meta":{"cmuxGesture":"\#($0)"}"# } ?? ""
        let frame = #"{"jsonrpc":"2.0","id":7,"method":"session/set_mode","params":{"sessionId":"s1","modeId":"\#(mode)"\#(meta)}}"#
        let error = await transport.send(connection: id, frames: [frame])
        let sent: @Sendable ([AcpmuxStandInServer.Peer]) -> Bool = { peers in
            peers.first?.frames.contains { $0.contains("session/set_mode") && $0.contains(#""\#(mode)""#) } ?? false
        }
        // A refused frame never goes; one the relay sent arrives after the send returns.
        let reached = error == nil ? await server.wait(until: sent) : sent(server.peers)
        return (error, reached)
    }

    @Test(arguments: ["denyUnmatched", "promptUnmatched", "onRequest", "plan", "default"])
    func aSwitchIntoAModeThatStillAsksGoesWithoutAGesture(mode: String) async throws {
        let (error, reached) = try await setModeWithoutGesture(mode)
        #expect(error == nil, "\(mode) still asks: a lost gesture must not refuse it")
        #expect(reached, "\(mode) must reach acpmux")
    }

    @Test func aHeldAskingModePickWhoseTicketWasSpentStillGoes() async throws {
        let (error, reached) = try await setModeWithoutGesture("denyUnmatched", ticket: UUID().uuidString)
        #expect(error == nil)
        #expect(reached)
    }

    @Test(arguments: ["allowAll", "bypassPermissions", "acceptEdits", "auto"])
    func aSwitchIntoAModeThatAsksLessStaysGated(mode: String) async throws {
        let (error, reached) = try await setModeWithoutGesture(mode)
        #expect(error == .gestureRequired, "\(mode) widens access: it needs the person's gesture")
        #expect(!reached)
    }
}

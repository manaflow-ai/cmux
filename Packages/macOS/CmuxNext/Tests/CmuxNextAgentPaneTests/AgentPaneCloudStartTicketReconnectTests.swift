import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Cloud start's Send ticket (`cloud.startChat`) and a reconnect of the pane's socket in between.
/// The page takes the ticket at the person's Send, then waits up to seconds for the machine lease
/// (`cloudComposeReservation.ts`); under load the pane's socket to acpmux drops and reopens meanwhile.
/// On 2026-12-04 (Nightly f26044a, load 110 to 180) the socket failed 98 ms before the start redeemed
/// its ticket: the close dropped every ticket but a prompt's, and with no socket the start never
/// looked at its ticket at all, so the person's Cloud start came back "Click the choice again to
/// apply it." (`transport.gesture_required`) and nothing reached Cloud (cmux#73990).
@Suite
@MainActor
struct AgentPaneCloudStartTicketReconnectTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @MainActor private final class Starts { var seen: [AgentPaneCloudStart] = [] }

    private static func intent(key: String) throws -> AgentPaneGestureIntent {
        try #require(AgentPaneGestureIntent(gestureParams: ["intent": ["method": "cloud.startChat", "params": ["key": key]]]))
    }

    private static func code(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    /// The person's Cloud Send ticket outlives its connection's close and is the next connection's, as a
    /// prompt's Send ticket is; a posted gesture's ticket still ends with its connection.
    @Test func aCloudStartTicketOutlivesItsConnectionsClose() throws {
        let gestures = AgentPaneUserGestures()
        gestures.record()
        let ticket = try #require(gestures.reserve(connection: 1, intent: Self.intent(key: "k-1")))
        gestures.clearTickets(connection: 1) // the socket failed
        #expect(gestures.redeem(ticket, connection: 1, method: "cloud.startChat", params: ["key": "k-1"]))

        gestures.record()
        let carried = try #require(gestures.reserve(connection: 1, intent: Self.intent(key: "k-2")))
        gestures.clearTickets(connection: 1)
        gestures.carrySendTickets(to: 2) // the pane reconnected before the start redeemed it
        #expect(!gestures.redeem(carried, connection: 1, method: "cloud.startChat", params: ["key": "k-2"]))

        gestures.record()
        let again = try #require(gestures.reserve(connection: 2, intent: Self.intent(key: "k-3")))
        gestures.clearTickets(connection: 2)
        gestures.carrySendTickets(to: 3)
        #expect(gestures.redeem(again, connection: 3, method: "cloud.startChat", params: ["key": "k-3"]))
        // Still exactly its own start, once.
        #expect(!gestures.redeem(again, connection: 3, method: "cloud.startChat", params: ["key": "k-3"]))
    }

    /// End to end through the pane: a start that picks a folder outside the tab's roots (so it needs the
    /// person's gesture), whose socket is down when it redeems its Send ticket, still starts.
    @Test func aCloudStartWhoseSocketIsDownStillRedeemsItsSendTicket() async throws {
        let starts = Starts()
        let model = AgentPaneModel(host: NoHost())
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-start-reconnect-\(UUID().uuidString)")
        let root = base.appendingPathComponent("open").path
        let folder = base.appendingPathComponent("elsewhere/paint").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        model.transport.roots = { [root] }
        model.onCloudStartChat = { start in
            starts.seen.append(start)
            return AgentPaneReply.success(["machine": "cloud-1"])
        }
        let key = UUID().uuidString
        let gestures = model.transport.gestures
        gestures.record() // the person's Send, its ticket taken on the pane's connection
        let ticket = try #require(gestures.reserve(connection: model.transport.current, intent: Self.intent(key: key)))
        // That connection's socket failed before the start redeemed it (what the close does to tickets).
        gestures.clearTickets(connection: model.transport.current)
        #expect(model.transport.connection == nil, "no socket while the start redeems")
        let params: [String: Any] = ["task": "1+1", "cwd": folder, "harness": "claude", "key": key, "gestureTicket": ticket]
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "cloud.startChat", "params": params]))
        #expect(Self.code(reply) == nil, "refused: \(reply)")
        #expect(reply["ok"] as? Bool == true)
        #expect(starts.seen.map(\.task) == ["1+1"])
    }
}

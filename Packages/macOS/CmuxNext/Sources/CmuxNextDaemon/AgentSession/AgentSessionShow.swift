import CmuxNextCompat
import Foundation

/// One client's look at a chat of another of the person's Macs: before each attach it decides whether the attach may go
/// (``AgentSessionShowOnly``).
public nonisolated final class AgentSessionShow: Sendable {
    /// The refusal of an attach that would start something on that Mac.
    public static let waitsForShow = "agent_session.waits_for_show"

    private let gate: AgentSessionShowOnly
    private let session: String

    /// `session`: acpmux's id of the chat.
    public init(gate: AgentSessionShowOnly, session: String) { (self.gate, self.session) = (gate, session) }

    /// The attach `page` as `show` lets it go; without one, an open.
    static func judged(_ page: [String: any Sendable], by show: AgentSessionShow?, on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration) async throws -> [String: any Sendable] {
        var page = page
        try await show?.judge(&page, on: transport, served, timeout: timeout)
        return page
    }

    /// The attach failed, or its connection: the click's permission is used up.
    func failed() { gate.close() }

    /// Marks attach `page` as a look where the daemon knows one. Throws ``waitsForShow`` where an
    /// older daemon would start something. No call uses a state this chat used before.
    private func judge(_ page: inout [String: any Sendable], on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration) async throws {
        if served.visible {
            page["visible"] = false
            return await gate.report(nil)
        }
        // The person's click opens the chat on this connection; the next one is judged again.
        let waits = await gate.opens(on: transport) ? nil
            : await gate.reads.waits(session, from: AgentSessionShowReader(transport: transport, timeout: timeout), served)
        await gate.report(waits)
        if waits != nil { throw AgentSessionAttachError(code: Self.waitsForShow, message: "showing this chat would start its agent") }
    }
}

import CmuxNextCompat
import Foundation

/// One client's look at a chat of another of the person's Macs: before each attach it decides whether the attach may go
/// (``AgentSessionShowOnly``).
public nonisolated final class AgentSessionShow: Sendable {
    /// The refusal of an attach that would start something on that Mac.
    public static let waitsForShow = "agent_session.waits_for_show"
    /// The refusal of an answer that is of another chat than the one that was judged.
    static let anotherChat = "agent_session.another_chat"

    private let gate: AgentSessionShowOnly
    private let session: String

    /// `session`: acpmux's id of the chat.
    public init(gate: AgentSessionShowOnly, session: String) { (self.gate, self.session) = (gate, session) }

    /// The number of the chat's tab in the daemon run that `served` tells of: a restart there gives each number anew.
    func number(on served: AgentSessionAttachServed) async throws -> UInt64 { try await gate.tab(on: served.generation).surface }

    /// The answer of `send`, which attaches with `page` as this side lets it go: by the rule, and only the chat that was judged.
    func attach(_ page: [String: any Sendable], on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration,
                send: ([String: any Sendable]) async throws -> Data) async throws -> Data {
        // The daemon attaches the chat its tab is bound to now, whatever name the page has for it.
        let session = try await gate.tab(on: served.generation).session ?? session
        var page = page
        try await judge(session, &page, on: transport, served, timeout: timeout)
        let answer = try await send(page)
        guard Self.names(session, in: answer) else {
            transport.close()
            throw AgentSessionAttachError(code: Self.anotherChat, message: "the machine answered with another chat")
        }
        return answer
    }

    /// The attach failed, or its connection: the click's permission is used up. Not by a try that was judged before the click.
    func failed(_ error: any Error) {
        if (error as? AgentSessionAttachError)?.code != Self.waitsForShow { gate.close() }
    }

    /// Whether the attach's `answer` is of `session`, an id or a name; one that names no chat denies nothing.
    private static func names(_ session: String, in answer: Data) -> Bool {
        let chat = ((try? JSONSerialization.jsonObject(with: answer)) as? [String: Any])?["session"] as? [String: Any]
        guard let id = chat?["sessionId"] as? String else { return true }
        return id == session || chat?["name"] as? String == session
    }

    /// Marks attach `page` as a look where the daemon knows one. Throws ``waitsForShow`` where an
    /// older daemon would start something. No call uses a state this chat used before.
    private func judge(_ session: String, _ page: inout [String: any Sendable], on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration) async throws {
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

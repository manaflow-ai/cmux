import CmuxNextCompat
import Foundation

/// One client's look at a chat of another of the person's Macs: before each attach it decides whether the attach may go
/// (``AgentSessionShowOnly``).
public nonisolated final class AgentSessionShow: Sendable {
    /// The refusal of an attach that would start something on that Mac.
    public static let waitsForShow = "agent_session.waits_for_show"

    private let gate: AgentSessionShowOnly
    private let session: String
    /// The connection the person's click opened the chat on.
    private let openedOn = Mutex<ObjectIdentifier?>(nil)

    /// `session`: acpmux's id of the chat.
    public init(gate: AgentSessionShowOnly, session: String) { (self.gate, self.session) = (gate, session) }

    /// The attach `page` as `show` lets it go; without one, an open.
    static func judged(_ page: [String: any Sendable], by show: AgentSessionShow?, on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration) async throws -> [String: any Sendable] {
        var page = page
        try await show?.judge(&page, on: transport, served, timeout: timeout)
        return page
    }

    /// Marks attach `page` as a look where the daemon knows one. Throws ``waitsForShow`` where an
    /// older daemon would start something. Each call reads the state anew.
    private func judge(_ page: inout [String: any Sendable], on transport: LineTransport, _ served: AgentSessionAttachServed, timeout: Duration) async throws {
        if served.visible {
            page["visible"] = false
            return await gate.report(nil)
        }
        // The person's click opens the chat on this connection; the next one is judged again.
        let connection = ObjectIdentifier(transport), asked = gate.takeOpen()
        let opened = openedOn.withLock { on in
            if asked { on = connection }
            return on == connection
        }
        let waits = opened ? nil : await Reads(transport: transport, timeout: timeout).waits(session, home: served.home)
        await gate.report(waits)
        if waits != nil { throw AgentSessionAttachError(code: Self.waitsForShow, message: "showing this chat would start its agent") }
    }

    /// Reads that wake nothing on the other Mac, on the connection of the attach.
    private struct Reads {
        /// The most pages one read of a list takes.
        static let listPages = 10

        let transport: LineTransport
        let timeout: Duration

        func waits(_ session: String, home: String?) async -> AgentSessionShowOnly.Waits? {
            var facts = AgentSessionShowOnly.Facts(status: await status(of: session), folder: nil, home: home)
            if let status = facts.status, AgentSessionShowOnly.liveStatuses.contains(status) {
                facts.folder = await folder(of: session)
            }
            if let waits = AgentSessionShowOnly.waits(facts) { return waits }
            facts.repository = await repository(of: facts.folder ?? "")
            return AgentSessionShowOnly.waits(facts)
        }

        /// The live status acpmux lists `session` under, `idle` when it lists it under none, nil when it cannot be read.
        private func status(of session: String) async -> String? {
            for status in AgentSessionShowOnly.liveStatuses {
                var cursor: JSONValue?
                for _ in 0..<Self.listPages {
                    var params: [String: any Sendable] = ["cmd": "mobile-chat-sessions", "status": status, "limit": 200]
                    if let cursor = cursor?.stringValue { params["cursor"] = cursor }
                    guard let list = try? await sessions(params), let rows = list["sessions"]?.arrayValue else { return nil }
                    if rows.contains(where: { $0["id"]?.stringValue == session && $0["state"]?.stringValue == status }) { return status }
                    cursor = list["next_cursor"]
                    if cursor?.stringValue == nil { break }
                }
                if cursor?.stringValue != nil { return nil }
            }
            return "idle"
        }

        private func sessions(_ request: [String: any Sendable]) async throws -> JSONValue {
            let fields = try JSONSerialization.data(withJSONObject: request)
            let response = try await transport.request(cmd: "mobile-chat-sessions", timeout: timeout) { id in Data(#"{"id":\#(id),"#.utf8) + fields.dropFirst() }
            return try JSONCoders.decode(JSONValue.self, from: AgentSessionAttachClient.data(of: response.line))
        }

        private func folder(of session: String) async -> String? {
            var params: [String: JSONValue] = ["limit": .number(200)]
            for _ in 0..<Self.listPages {
                guard let rows = try? await resource("chat.list", params).arrayValue, let last = rows.last else { return nil }
                if let row = rows.first(where: { $0["id"]?.stringValue == session }) { return row["cwd"]?.stringValue }
                guard rows.count == 200, let id = last["id"], let at = last["updated_ms"] ?? last["created_ms"] else { return nil }
                (params["before_id"], params["before_ms"]) = (id, at)
            }
            return nil
        }

        private func repository(of folder: String) async -> AgentSessionShowOnly.Repository {
            do {
                let status = try await resource("git.status", ["path": .string(folder)])
                return status["root"]?.stringValue.map { .root($0) } ?? .unreadable
            } catch DaemonError.command(_, _, _, let details, _) where details?["code"]?.stringValue == "not_a_repository" {
                return .none
            } catch {
                return .unreadable
            }
        }

        private func resource(_ operation: String, _ params: [String: JSONValue]) async throws -> JSONValue {
            let response = try await transport.request(cmd: operation, timeout: timeout) { id in
                try ResourceRequestEnvelope(id: id, operation: operation, params: params, idempotencyKey: nil).line()
            }
            return try ResourceRequestEnvelope.decodeResult(JSONValue.self, from: response.line)
        }
    }
}

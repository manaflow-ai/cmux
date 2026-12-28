import CmuxNextCompat
import Foundation

/// What another of the person's Macs says of its chats, for all its tabs here. After a reconnect they ask together, and one
/// read answers them; a chat never uses the same read twice, so its next attach sees the state of then.
public actor AgentSessionShowReads {
    /// How long a read answers a chat that did not use it, from its start: one read can take long.
    static let fresh: Duration = .seconds(1)

    private final class Read {
        /// The daemon that answered: after its restart no agent it named runs.
        let daemon: DaemonGeneration?
        let chats: Task<AgentSessionShowReader.Chats, Never>
        var repositories: [String: Task<AgentSessionShowOnly.Repository, Never>] = [:]
        var used: Set<String> = []
        let began = ContinuousClock.now

        init(daemon: DaemonGeneration?, chats: Task<AgentSessionShowReader.Chats, Never>) { (self.daemon, self.chats) = (daemon, chats) }
    }

    private var read: Read?

    public init() {}

    /// Why `session` waits for a click, by the state its Mac says now; nil: an attach starts nothing there.
    func waits(_ session: String, from reader: AgentSessionShowReader, _ served: AgentSessionAttachServed) async -> AgentSessionShowOnly.Waits? {
        let (read, shared) = read(for: session, from: reader, daemon: served.generation)
        var chats = await read.chats.value
        // The connection that read for all may have ended: this chat then asks on its own.
        if shared, chats.status(of: session) == nil { chats = await reader.chats() }
        let status = chats.status(of: session)
        var facts = AgentSessionShowOnly.Facts(status: status, folder: chats.folder(of: session), home: served.home)
        if let waits = AgentSessionShowOnly.waits(facts) { return waits }
        facts.repository = await repository(of: facts.folder ?? "", in: read, from: reader)
        if let waits = AgentSessionShowOnly.waits(facts) { return waits }
        // All that took time: the state again, as the last thing before the attach.
        facts.status = await reader.status(of: session, before: status ?? "")
        return AgentSessionShowOnly.waits(facts)
    }

    private func read(for session: String, from reader: AgentSessionShowReader, daemon: DaemonGeneration?) -> (Read, shared: Bool) {
        if let read, read.daemon == daemon, ContinuousClock.now - read.began < Self.fresh, read.used.insert(session).inserted {
            return (read, true)
        }
        // task-owner: the read; it ends with its answers or with the reader's connection
        let new = Read(daemon: daemon, chats: Task { await reader.chats() })
        new.used = [session]
        read = new
        return (new, false)
    }

    /// Asked only for a folder the rule lets git look into.
    private func repository(of folder: String, in read: Read, from reader: AgentSessionShowReader) async -> AgentSessionShowOnly.Repository {
        if let asked = read.repositories[folder], case let answer = await asked.value, answer != .unreadable { return answer }
        // task-owner: the read, as above
        let task = Task { await reader.repository(of: folder) }
        read.repositories[folder] = task
        return await task.value
    }
}

/// Reads that wake nothing on the other Mac, on the connection of an attach.
struct AgentSessionShowReader: Sendable {
    /// The most pages one read of a list takes.
    static let listPages = 10

    /// The chats whose agent runs, and their folders.
    struct Chats: Sendable {
        var statuses: [String: String] = [:]
        var folders: [String: String] = [:]
        /// Every list was read to its end.
        var complete = true

        /// The live status acpmux lists `session` under, `idle` when it lists it under none, nil when that is not known:
        /// the lists have ids only.
        func status(of session: String) -> String? { statuses[session] ?? (complete && AgentSessionShowOnly.id(in: session) != nil ? "idle" : nil) }

        func folder(of session: String) -> String? { folders[session] }
    }

    let transport: LineTransport
    let timeout: Duration

    func chats() async -> Chats {
        var chats = Chats()
        for status in AgentSessionShowOnly.liveStatuses where chats.complete { await list(status, into: &chats) }
        if !chats.statuses.isEmpty { chats.folders = await folders(of: Set(chats.statuses.keys)) }
        return chats
    }

    /// The live status of `session` now, as ``Chats/status(of:)`` says it. `before`: the one it had, which is asked first.
    func status(of session: String, before: String) async -> String? {
        var chats = Chats()
        for status in [before] + AgentSessionShowOnly.liveStatuses.filter({ $0 != before }) where chats.complete && chats.statuses[session] == nil {
            await list(status, into: &chats)
        }
        return chats.status(of: session)
    }

    private func list(_ status: String, into chats: inout Chats) async {
        var cursor: JSONValue?
        for page in 1...Self.listPages {
            var params: [String: any Sendable] = ["cmd": "mobile-chat-sessions", "status": status, "limit": 200]
            if let cursor = cursor?.stringValue { params["cursor"] = cursor }
            guard let list = try? await sessions(params), let rows = list["sessions"]?.arrayValue else {
                chats.complete = false
                return
            }
            for row in rows where row["state"]?.stringValue == status {
                if let id = row["id"]?.stringValue, chats.statuses[id] == nil { chats.statuses[id] = status }
            }
            cursor = list["next_cursor"]
            if cursor?.stringValue == nil { return }
            if page == Self.listPages { chats.complete = false }
        }
    }

    private func sessions(_ request: [String: any Sendable]) async throws -> JSONValue {
        let fields = try JSONSerialization.data(withJSONObject: request)
        let response = try await transport.request(cmd: "mobile-chat-sessions", timeout: timeout) { id in Data(#"{"id":\#(id),"#.utf8) + fields.dropFirst() }
        return try JSONCoders.decode(JSONValue.self, from: AgentSessionAttachClient.data(of: response.line))
    }

    /// The folder of each of `sessions` that the first pages list.
    private func folders(of sessions: Set<String>) async -> [String: String] {
        var params: [String: JSONValue] = ["limit": .number(200)], folders: [String: String] = [:], left = sessions
        for _ in 0..<Self.listPages {
            guard let rows = try? await resource("chat.list", params).arrayValue, let last = rows.last else { break }
            for row in rows {
                if let id = row["id"]?.stringValue, left.remove(id) != nil { folders[id] = row["cwd"]?.stringValue }
            }
            guard !left.isEmpty, rows.count == 200, let id = last["id"], let at = last["updated_ms"] ?? last["created_ms"] else { break }
            (params["before_id"], params["before_ms"]) = (id, at)
        }
        return folders
    }

    func repository(of folder: String) async -> AgentSessionShowOnly.Repository {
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

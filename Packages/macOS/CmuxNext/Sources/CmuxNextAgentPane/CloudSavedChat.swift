public import CmuxNextCloud
import CmuxNextDaemon
public import Foundation

/// A Cloud chat as cmux Cloud keeps it outside its machine (cmux#66354): the chat's trajectory,
/// read with the person's own session from `/v1/cloud/machines/{machine}/trajectories/read`, never
/// from the machine, so a paused machine's chat opens on its rows without waking it (the person:
/// "the pausing of the vm should not affect the chat because we can still read the filesystem").
///
/// Which read comes next and the tail it makes are Rust's (cmux-cloud-machine `saved_chat.rs`, FFI
/// `cloud_machine_saved_chat_next`); this only sends each read and hands its answer back.
public nonisolated struct CloudSavedChat {
    public init() {}
    /// One POST to the API Worker as the person (path, JSON body): its status and body.
    public typealias Post = @Sendable (_ path: String, _ body: Data) async throws -> (status: Int, body: Data)

    struct Page: Codable { var generation: Int64?; var last_seq: UInt64?; var lines: [String]?; var has_more: Bool? }
    struct Reads: Encodable { var head: Page?; var pages: [Page] = []; var missing = false }
    /// `{read: {after_seq, limit}}` or `{done: {tail}}` (a null tail: none).
    struct Next: Decodable {
        struct Read: Decodable { var after_seq: UInt64; var limit: UInt64 }
        struct Done: Decodable { var tail: CmuxNextDaemon.JSONValue? }
        var read: Read?
        var done: Done?
    }
    struct Answer: Decodable { var ok: Bool?; var value: Page? }

    /// The reader of machine `machine`'s chats, as the person signed in to `auth`: each read through the bundled cmux's
    /// `cloud install-post` to the owner API (``CloudConfiguration/ownerAPIBaseURL(environment:)``), never to the machine.
    @MainActor public static func reader(machine: String, auth: CloudAuth) -> @Sendable (String) async -> Data? {
        let transport = InstallHTTPTransport(baseURL: auth.configuration.ownerAPIBaseURL(environment: ProcessInfo.processInfo.environment),
                                             buildSpace: auth.configuration.buildSpace, machineIO: auth.machineIO)
        return { session in
            guard let bearer = try? await auth.tokens().access else { return nil }
            let post: Post = { path, body in
                let reply = try await transport.send(path, json: body, bearer: bearer, headers: [:], attempt: 10)
                return (reply.status, reply.body)
            }
            return await tail(machine: machine, session: session, post: post)
        }
    }

    /// The chat pane's tail of chat `session` on machine `machine` (`tailCache.ts` `tailFromHost`'s shape), or nil
    /// when cmux Cloud keeps no copy of it, or a read fails. At most ten requests, each body encoded and each answer decoded
    /// off the main actor.
    @concurrent public static func tail(machine: String, session: String, post: Post) async -> Data? {
        guard machine.hasPrefix("vm_"), !machine.contains("/"), !session.isEmpty, !session.contains("/") else { return nil }
        var reads = Reads()
        for _ in 0..<reads.limit {
            guard let next = CloudMachineRules().call("cloud_machine_saved_chat_next", reads, as: Next.self) else { return nil }
            guard let read = next.read else {
                guard let tail = next.done?.tail, tail != .null else { return nil }
                return try? JSONEncoder().encode(tail)
            }
            let body = (try? JSONSerialization.data(withJSONObject: ["session": session, "after_seq": read.after_seq, "limit": read.limit])) ?? Data()
            guard let reply = try? await post("v1/cloud/machines/\(machine)/trajectories/read", body) else { return nil }
            if reply.status == 404 { reads.missing = true; continue }
            guard reply.status == 200, let page = (try? JSONDecoder().decode(Answer.self, from: reply.body))?.value else { return nil }
            if reads.head == nil { reads.head = page } else { reads.pages.append(page) }
        }
        return nil
    }
}

extension CloudSavedChat.Reads {
    /// The head, the tail's pages (cmux-cloud-machine `MAX_PAGES`, 8) and the answer that ends them.
    nonisolated var limit: Int { 10 }
}

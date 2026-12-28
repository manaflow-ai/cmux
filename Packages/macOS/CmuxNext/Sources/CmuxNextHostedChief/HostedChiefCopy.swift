import CmuxNextCompat
import CmuxEgress
import CmuxNextDaemon
import CmuxNextHomeEngine
import Foundation

/// A refusal of the API Worker (`code` is the owner's error code) or a reply that does not parse.
public enum HostedChiefError: Error, Equatable {
    case owner(code: String, message: String)
    case badReply
}

/// The one-time copy of this Mac's Chief into the Hosted Chief (Lawrence
/// 2026-10-19: Cloud Chief is the default). Copy only: the local Chief home
/// is read through the memory tool's read-only export and the owner's
/// history reads; nothing local is moved or deleted. Every step can run again:
/// the memory copy resumes from the brain's count, the history import from
/// the conversation's `last_seq`, and each step skips when its target is not empty.
@MainActor
final class HostedChiefCopy {
    /// One request to the API Worker as the signed-in user.
    struct HTTP {
        let base: URL
        let token: @MainActor () async throws -> String
        /// Headers every request carries besides the bearer: a tagged dev build's `X-Cmux-Build-Space`.
        var headers: [String: String] = [:]

        /// The status and the decoded JSON object (empty when the body is not one).
        func send(_ method: String, _ path: String, query: [URLQueryItem] = []) async throws -> (status: Int, json: [String: Any]) {
            let reply = try await send(method, path, query: query, data: nil)
            return (reply.status, await Self.decode(reply.body))
        }

        /// The status and the decoded JSON object, encoding `body` off the main actor (memory batches can reach 900 KB).
        func send<Body: Encodable & Sendable>(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Body) async throws -> (status: Int, json: [String: Any]) {
            // The memory batches are measured in this form (no escaped slashes).
            let data = try await Self.encode(body)
            let reply = try await send(method, path, query: query, data: data)
            return (reply.status, await Self.decode(reply.body))
        }

        @concurrent nonisolated static func encode<Body: Encodable & Sendable>(_ body: Body) async throws -> Data {
            try JSONCoders.encodeWithoutEscapingSlashes(body)
        }

        /// The status and the body of one request whose body is already encoded.
        func send(_ method: String, _ path: String, query: [URLQueryItem] = [], data: Data?) async throws -> (status: Int, body: Data) {
            var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
            if !query.isEmpty { components?.queryItems = query }
            guard let url = components?.url else { throw HostedChiefError.badReply }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 60
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.setValue("Bearer \(try await token())", forHTTPHeaderField: "authorization")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.httpBody = data
            let (reply, response) = try await CmuxEgress.shared(site: "CmuxNextHostedChief.HostedChiefCopy").data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, reply)
        }

        /// The reply's JSON object off the main actor (a history page can be large).
        @concurrent nonisolated static func decode(_ data: Data) async -> sending [String: Any] {
            (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }

        nonisolated static func errorCode(_ json: [String: Any]) -> String? { (json["error"] as? [String: Any])?["code"] as? String }
    }

    let http: HTTP
    /// `v1/ops` as the signed-in user (FeedService.call).
    let ops: @MainActor (_ body: [String: Any]) async throws -> [String: Any]
    let chief: String
    let conversation: String
    /// This run turned the brain off for the memory copy (it turns it on again at the end or on a failure).
    private(set) var brainTurnedOff = false
    /// One id per run: every import key holds it, so a later run never replays an earlier run's
    /// keys with other content (idempotency.conflict); a run resumes from the conversation's `last_seq`.
    private let run = UUID().uuidString.lowercased()

    init(http: HTTP, ops: @escaping @MainActor (_ body: [String: Any]) async throws -> [String: Any], chief: String, conversation: String) {
        self.http = http
        self.ops = ops
        self.chief = chief
        self.conversation = conversation
    }

    // MARK: Brain

    /// A well-formed agent id no account owns: the brain route answers it 403
    /// where Chief brains run and 404 where they do not (cmux-next-ios lookUp).
    nonisolated static let probeAgent = "agent_00000000000000000000000000"

    /// Whether this service runs Cloud Chief brains (nil: unknown, the probe failed): `hosted_copy_brains`.
    static func brainsAvailable(_ http: HTTP) async -> Bool? {
        let status = try? await http.send("GET", "v1/chiefs/\(probeAgent)/brain").status
        return (try? ChiefHomeRules().call("hosted_copy_brains", object: ["status": status ?? NSNull()]))?["available"] as? Bool
    }

    /// The brain's `enabled` setting.
    func brainEnabled() async throws -> Bool {
        let reply = try await http.send("GET", "v1/chiefs/\(chief)/brain")
        guard reply.status == 200 else { throw HostedChiefError.owner(code: HTTP.errorCode(reply.json) ?? "http_\(reply.status)", message: "brain status") }
        let value = reply.json["value"] as? [String: Any]
        return (value?["config"] as? [String: Any])?["enabled"] as? Bool ?? false
    }

    private nonisolated struct BrainEnabledBody: Encodable, Sendable { let enabled: Bool }
    private nonisolated struct MemoryBatchBody: Encodable, Sendable { let after: Int; let main: [String]; let tree: [String]; let done: Bool }

    func setBrain(enabled: Bool) async throws {
        // Only `enabled`: the user's model and effort stay as they are.
        let reply = try await http.send("PUT", "v1/chiefs/\(chief)/brain", body: BrainEnabledBody(enabled: enabled))
        guard reply.status == 200 else { throw HostedChiefError.owner(code: HTTP.errorCode(reply.json) ?? "http_\(reply.status)", message: "brain update") }
        if !enabled { brainTurnedOff = true } else { brainTurnedOff = false }
    }

    // MARK: Memory

    /// Lines of the memory export (`memory export --text`): main/ and tree/ day files, in file name and line order.
    @concurrent static func exportLines(_ directory: URL) async throws -> (main: [String], tree: [String]) {
        func lines(_ sub: String) throws -> [String] {
            let folder = directory.appendingPathComponent(sub, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".jsonl") }.sorted()
            return try files.flatMap { name in
                // concurrency-allow: @concurrent: runs on the global executor, never the main actor
                try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
                    .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            }
        }
        return (try lines("main"), try lines("tree"))
    }

    enum MemoryOutcome: Equatable, Sendable { case copied(Int), skipped(String) }

    /// PUTs the export into the brain's empty memory in batches whose JSON body
    /// stays under `maxBytes`: the main lines (by `i`) after the brain's count
    /// first, then the tree lines (by `l`, `i`), the last batch `done` (also
    /// for an empty export). A memory the brain already has is not touched; a
    /// memory another copy started (`importing`) is continued only when
    /// `mayContinue` (this Mac started it). `started` runs before the first write.
    func copyMemory(main: [String], tree: [String], mayContinue: Bool, started: () -> Void, maxBytes: Int = 900_000) async throws -> MemoryOutcome {
        let path = "v1/chiefs/\(chief)/memory"
        let query = [URLQueryItem(name: "conversation", value: conversation)]
        let rules = ChiefHomeRules()
        var brainOnRetries = 0
        var orderRetries = 0
        // cmux-home-rules `hosted_copy_memory_status` bounds the attempts: the first, 2 after brain_on, 2 after out_of_order.
        var attempts = 5
        var attempt = 0
        attempt: while attempt < attempts {
            attempt += 1
            let status = try await http.send("GET", path, query: query)
            let value = status.json["value"] as? [String: Any]
            let read = try rules.call("hosted_copy_memory_status", object: [
                "status": status.status, "state": value?["state"] ?? NSNull(),
                "code": HTTP.errorCode(status.json) ?? NSNull(), "mayContinue": mayContinue,
            ])
            attempts = (read["attempts"] as? Int) ?? attempts
            switch read["action"] as? String {
            case "skip": return .skipped(read["reason"] as? String ?? "")
            case "copy": break
            default: throw HostedChiefError.owner(code: read["code"] as? String ?? "http_\(status.status)", message: "memory status")
            }
            var count = (value?["count"] as? NSNumber)?.intValue ?? 0
            started()
            // Tree lines go after every main line (each covers stored messages); a resumed copy sends them again (upserts).
            let planned = try rules.call("hosted_copy_memory_batches", object: ["main": main, "tree": tree, "count": count, "maxBytes": maxBytes])
            for batch in planned["batches"] as? [[String: Any]] ?? [] {
                let batchMain = batch["main"] as? [String] ?? []
                let body = MemoryBatchBody(after: count, main: batchMain, tree: batch["tree"] as? [String] ?? [], done: batch["done"] as? Bool ?? true)
                let reply = try await http.send("PUT", path, query: query, body: body)
                if reply.status == 200 {
                    count = ((reply.json["value"] as? [String: Any])?["count"] as? NSNumber)?.intValue ?? count + batchMain.count
                    continue
                }
                let refusal = try rules.call("hosted_copy_memory_refusal", object: [
                    "status": reply.status, "code": HTTP.errorCode(reply.json) ?? NSNull(),
                    "brainOnRetries": brainOnRetries, "orderRetries": orderRetries,
                ])
                switch refusal["action"] as? String {
                case "skip": return .skipped(refusal["reason"] as? String ?? "")
                case "brainOff":
                    // A brain that is on would answer while the memory is half copied: off, copy, on (the caller).
                    brainOnRetries += 1
                    try await setBrain(enabled: false)
                    continue attempt
                case "restart":
                    // Another copy got further: start again from the brain's count.
                    orderRetries += 1
                    continue attempt
                default: throw HostedChiefError.owner(code: refusal["code"] as? String ?? "http_\(reply.status)", message: "memory copy")
                }
            }
            return .copied(count)
        }
        throw HostedChiefError.owner(code: "memory_retries", message: "memory copy")
    }

    // MARK: History

    enum HistoryOutcome: Equatable, Sendable { case copied(UInt64), partial(UInt64, String), skipped(String) }

    /// Imports `messages` (the local Chief conversation, ascending, seq 1...n)
    /// into the Hosted Chief's empty main conversation (`conversation.import`
    /// with `fill`), then commits it. The first call of a run replays the
    /// conversation's `last_seq` when an earlier run began it, so the import
    /// resumes after it. A refusal in the middle commits what is in (partial,
    /// logged): the conversation never stays `importing`.
    func copyHistory(_ messages: [[String: Any]], host: String, localID: String) async throws -> HistoryOutcome {
        guard !messages.isEmpty else { return .skipped("empty") }
        let source: [String: Any] = ["kind": "mac", "host": host, "local_id": localID]
        var starts = 0
        func begin() async throws -> [String: Any] {
            starts += 1
            return try await op("conversation.import", key: "hosted-chief-import-\(run)-start-\(starts)",
                                params: ["id": conversation, "fill": true, "source": source, "messages": try firstBatch(messages)])
        }
        var reply: [String: Any]
        do {
            reply = try await begin()
        } catch let HostedChiefError.owner(code, message) {
            // The main conversation has its own messages, or the owner refuses the copy: nothing to resume.
            // Any other error (rate limit, server failure) throws: the next run tries again.
            guard try refusal(code, first: true, starts: starts) == "skip" else { throw HostedChiefError.owner(code: code, message: message) }
            return .skipped(code)
        }
        if reply["state"] as? String == "active" { return .skipped("already_imported") }
        var last = (reply["last_seq"] as? NSNumber)?.uint64Value ?? 0
        let total = UInt64(messages.count)
        while last < total {
            let batch = try firstBatch(Array(messages[Int(last)...]))
            do {
                reply = try await op("conversation.import", key: "hosted-chief-import-\(run)-\(last)",
                                     params: ["id": conversation, "after_seq": last, "messages": batch])
            } catch let HostedChiefError.owner(code, _) {
                let action = try refusal(code, first: false, starts: starts)
                if action == "begin" {
                    // Another run moved it: read where it stands (the first call replays its last_seq).
                    reply = try await begin()
                    if reply["state"] as? String == "active" { return .skipped("already_imported") }
                    last = (reply["last_seq"] as? NSNumber)?.uint64Value ?? last
                    continue
                }
                // Only a refusal of the content commits a partial copy; a transient error throws and
                // the next run resumes from the conversation's last_seq (the first call replays it).
                guard action == "commit" else { throw HostedChiefError.owner(code: code, message: "history import") }
                return try await commit(last, refused: code)
            }
            let moved = (reply["last_seq"] as? NSNumber)?.uint64Value ?? last + UInt64(batch.count)
            guard moved > last else { return try await commit(last, refused: "import_stalled") }
            last = moved
        }
        return try await commit(last, refused: nil)
    }

    /// cmux-home-rules `hosted_copy_history_refusal`: `skip` (first call), `begin`, `commit` or `fail`.
    private func refusal(_ code: String, first: Bool, starts: Int) throws -> String {
        let reply = try ChiefHomeRules().call("hosted_copy_history_refusal", object: ["code": code, "first": first, "starts": starts])
        return reply["action"] as? String ?? "fail"
    }

    /// The first import batch of `messages` (`hosted_copy_batches`: at most 200 messages and about 700 KB).
    private func firstBatch(_ messages: [[String: Any]]) throws -> [[String: Any]] {
        let reply = try ChiefHomeRules().call("hosted_copy_batches", object: ["messages": messages])
        let count = (reply["counts"] as? [Int])?.first ?? messages.count
        return Array(messages.prefix(count))
    }

    private func commit(_ last: UInt64, refused: String?) async throws -> HistoryOutcome {
        _ = try await op("conversation.import.commit", key: "hosted-chief-import-commit-\(run)-\(last)", params: ["id": conversation, "last_seq": last])
        return refused.map { .partial(last, $0) } ?? .copied(last)
    }

    private func op(_ name: String, key: String, params: [String: Any]) async throws -> [String: Any] {
        let reply = try await ops(["op": name, "origin": "user", "idempotency_key": key, "params": params])
        // The ops envelope: a refusal carries `_tag` and `code`, a success its `value`.
        if reply["_tag"] != nil, let code = reply["code"] as? String { throw HostedChiefError.owner(code: code, message: reply["message"] as? String ?? code) }
        return reply["value"] as? [String: Any] ?? [:]
    }
}

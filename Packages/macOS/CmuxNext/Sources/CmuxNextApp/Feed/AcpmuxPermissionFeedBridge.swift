import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextCompat; import CmuxNextWakeups
import Foundation
import os
import CmuxNextFeedClient; import CmuxNextSettings

/// The feed bridge for agent permission prompts (cx-aocz, D11 on
/// manaflow-ai/cmux#13742): the person answers an acpmux prompt on the phone,
/// this Mac app answers acpmux for them.
///
/// - Its own acpmux connection presents this launch's person key in its first
///   `initialize` (acpmux `hub/person.rs`), then watches every session. It is
///   not the agent pane's relay: no page frame ever reaches it.
/// - Each pending prompt becomes one feed `approve` request (tool, the exact
///   command, a short input summary; secret shapes scrubbed, env never sent).
///   A question (`acpmuxIsQuestion`) becomes a notice instead, with no answer:
///   the person answers it in the chat.
///   The ids of the items it posted are kept in memory for this launch only:
///   a look-alike item another local client posted through `feed.request` is
///   never trusted, whatever its poster says.
/// - An answer counts only when the feed owner accepted it from the person's
///   own client (feed.answer is user-only, same account, origin user) AND its
///   authenticated `by` is an install that is not this Mac's own install. A
///   session answer (`session:<user>`, which a browser or a process on this
///   Mac could hold) answers nothing.
/// - Before it answers, it re-reads the prompt: still pending, the same request
///   (sha256 of its canonical JSON), and the option the decision maps to is
///   offered. The phone has the Mac banner's answers (T45, Aziz: "everything should be
///   allowed by default"): Allow once maps to `allow_once`, Always to `allow_always` when
///   offered, deny to the offered reject option. Then `_acpmux/permission_respond` with
///   `answeredBy {device: <by>, feedItem: <id>}`. An expired, cancelled or
///   already closed prompt answers nothing.
///
/// Residual risks (named in cx-aocz): a DEV ad-hoc build keeps the Stack
/// session in a plain file (Keychain is unavailable) and ~/.secrets holds the
/// dogfood Stack password, so in DEV a Mac-side agent could register its own
/// "ios" install and answer: DEV is not device-bound. A browser session on this
/// Mac driven by a Mac-side agent is a session answer and is refused here; the
/// CUA and dialog rules cover what else such an agent could do.
@MainActor
final class AcpmuxPermissionFeedBridge {

    /// What one posted feed item stands for.
    struct Posted: Equatable {
        let session: String
        let permission: String
        let digest: String
        /// sha256 of the shown text this Mac posted (FeedApproveShownText):
        /// what the phone's proof must cover.
        let shown: String
        /// A question's notice: withdrawn when answered elsewhere, never answered from the feed.
        var notice = false
    }

    /// This Mac's context and the owner's presence keys, read fresh for each
    /// allow (FeedApproveProofCheck).
    typealias PresenceKeys = @MainActor () async throws
        -> (context: FeedApproveProofCheck.Context, keys: [String: FeedApproveProofCheck.Key])

    /// One feed call to the API Worker as the signed-in person.
    typealias Owner = @MainActor (_ path: String, _ body: [String: Any]) async throws -> [String: Any]

    /// The acpmux this app runs: its socket, and the executable its server peer must be.
    private let environment: AcpmuxEnvironment
    private var socket: String { environment.socketPath }
    private let owner: Owner
    private let isSignedIn: @MainActor () -> Bool
    /// This Mac's own install id (the `inst` claim of its install token).
    private let ownInstall: @Sendable () async -> String?
    /// An allow counts only with a valid signature by a key that only the
    /// person's real phone holds (cx-aocz: an App-Attested presence key).
    /// Install kind alone is not proof of a phone: a process with the user's
    /// session can register an "ios" install. A deny needs no proof.
    private let presenceKeys: PresenceKeys
    private var connection: AcpmuxCheckedLine?
    private var reconnect: Task<Void, Never>?
    private var backoff = Backoff(initial: .milliseconds(500), maximum: .seconds(30))
    private var nextID = 10
    /// Recovery's info reads, kept for the bridge's life: one outstanding per session, a late answer posted.
    private let pendingReads: AcpmuxPendingReads
    /// The session-list filters this connection's acpmux serves (its `initialize`).
    private var listGate = AcpmuxSessionListGate(capabilities: [])
    /// Waiting requests by id; both `call` and `handle` are `@MainActor`, so the result passes directly without re-encoding.
    private var replies: [Int: CheckedContinuation<CmuxNextSettings.JSONValue?, Never>] = [:]
    private nonisolated static let initializeFrame = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientInfo":{"name":"cmux-next-feed-bridge","version":"1"},"clientCapabilities":{}}}"#.utf8) + Data([0x0A])
    /// Feed item id -> the prompt it carries. This launch only.
    private(set) var posted: [String: Posted] = [:]
    /// Permission ids being posted or posted (one item per prompt).
    private var postedPermissions: Set<String> = []
    /// `_acpmux/permission_pending` notices handled to the end (posted or skipped): a test's wait before it reads ``posted``.
    private(set) var pendingNoticesHandled = 0
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "acpmux.feed-bridge")

    init(environment: AcpmuxEnvironment, owner: @escaping Owner, isSignedIn: @escaping @MainActor () -> Bool,
         ownInstall: @escaping @Sendable () async -> String?,
         presenceKeys: @escaping PresenceKeys, pendingReads: AcpmuxPendingReads = .feed) {
        (self.environment, self.pendingReads, self.owner) = (environment, pendingReads, owner)
        (self.isSignedIn, self.ownInstall, self.presenceKeys) = (isSignedIn, ownInstall, presenceKeys)
    }

    /// Starts the watch (idempotent).
    func start() { if connection == nil, reconnect == nil { connect() } }

    // Not an isolated deinit: its runtime hop traps when the bridge is released inside an action's
    // task-local scope (cx-t7hu). Both fields are Sendable, so teardown needs no main actor.
    nonisolated deinit { reconnect?.cancel(); connection?.cancel() }

    // MARK: acpmux

    /// Connects on a socket whose server peer is checked on that very connection, before its
    /// first frame (``AcpmuxCheckedLine``): a listener that took the path never gets a proof.
    private func connect() {
        reconnect = nil
        guard FileManager.default.fileExists(atPath: socket) else { return scheduleReconnect() }
        let line = AcpmuxCheckedLine(environment: environment)
        connection = line
        let batch = MainActorLineBatch<CmuxNextSettings.JSONValue> { [weak self] drain in
            guard let self, self.connection === line else { return }
            for message in drain.values { handle(message); if connection !== line { return } }
            if drain.overflowed || drain.closed { line.cancel(); lost(line) }
        }
        line.start(send: Self.initializeFrame, onLine: { if let v = try? JSONCoders.decode(CmuxNextSettings.JSONValue.self, from: $0) { batch.submit(v) } }, onClose: { batch.close() })
    }

    /// The `initialize` reply: the person proof for its challenge as the SECOND request (acpmux
    /// `hub/person.rs`, transport unix), then `_acpmux/watch` over every session.
    private func initialized(_ result: [String: Any]?, on line: AcpmuxCheckedLine) {
        listGate = AcpmuxSessionListGate(initialize: result)
        let challenge = ((result?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["personChallenge"] as? [String: Any]
        if let nonce = challenge?["nonce"] as? String, let id = challenge?["connection"] as? String,
           let proof = line.personProof(nonce: nonce, connection: id) {
            line.send(Data(acpmuxRequest: 2, method: "_acpmux/person_prove", params: ["proof": proof]))
        } else {
            logger.error("feed bridge: no person challenge or no key for this daemon; phone answers stay refused")
        }
        line.send(.acpmuxFeedWatch)
    }

    private func lost(_ line: AcpmuxCheckedLine) {
        guard connection === line else { return }
        connection = nil
        for (_, waiter) in replies { waiter.resume(returning: nil) }
        replies = [:]
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnect?.cancel()
        // task-owner: AcpmuxPermissionFeedBridge.reconnect: one backoff wait after a lost or absent socket.
        reconnect = Task { [weak self] in
            guard var backoff = self?.backoff else { return }
            // concurrency-allow: Backoff.wait is an async sleep after a failure, not a blocking wait.
            do { try await backoff.wait(owner: "acpmux-feed-bridge.reconnect") } catch { return }
            self?.backoff = backoff
            self?.connect()
        }
    }

    /// One request on the bridge's own connection; nil when it closed or failed.
    private func call(_ method: String, _ params: [String: Any]) async -> [String: Any]? {
        guard let connection else { return nil }
        nextID += 1
        let id = nextID
        let data = Data(acpmuxRequest: id, method: method, params: params)
        let reply: CmuxNextSettings.JSONValue? = await withCheckedContinuation { waiter in
            replies[id] = waiter
            connection.send(data)
        }
        return reply?.foundationObject as? [String: Any]
    }

    private func handle(_ value: CmuxNextSettings.JSONValue) {
        guard case .object(let message) = value else { return }
        if let id = message["id"]?.doubleValue.map(Int.init) {
            if id == 1 {
                if let connection { initialized(message["result"]?.foundationObject as? [String: Any], on: connection) }
            } else if id == 2, message["result"]?.objectValue?["person"]?.boolValue != true {
                logger.error("feed bridge: acpmux refused the person proof; phone answers stay refused")
            } else if id == 3, message["result"] != nil {
                backoff.reset()
                Task { await self.recoverPending() }
            } else if let waiter = replies.removeValue(forKey: id) {
                waiter.resume(returning: message["error"] == nil ? (message["result"] ?? .object([:])) : nil)
            }
            return
        }
        guard let method = message["method"]?.stringValue, let params = message["params"]?.foundationObject as? [String: Any] else { return }
        switch method {
        case "_acpmux/permission_pending":
            guard let session = AcpmuxPendingReads.sessionKey(params), let permission = params["permissionId"] as? String,
                  let request = params["request"] as? [String: Any] else { return }
            Task { await self.post(session: session, permission: permission, request: request); self.pendingNoticesHandled += 1 }
        case "_acpmux/session_changed":
            let kind = params["kind"] as? String
            if kind == "permission_decision" || kind == "permission_resolved",
               let session = AcpmuxPendingReads.sessionKey(params) {
                Task { await self.withdrawResolved(in: session) }
            }
        default:
            break
        }
    }

    /// The pending prompts of `session`, from `_acpmux/info`.
    private func pending(of session: String) async -> [[String: Any]] {
        (await call("_acpmux/info", ["sessionId": session]))?["pending"] as? [[String: Any]] ?? []
    }

    /// Prompts pending before this connection, each session read on its own (``AcpmuxPendingReads/feed``).
    private func recoverPending() async {
        guard let rows = await listGate.pendingSessions(call: { await self.call($0, $1) }) else { return }
        await pendingReads.forEachPrompt(rows, read: { [weak self] in await self?.call("_acpmux/info", ["sessionId": $0]) }) { [weak self] session, permission, request in
            await self?.post(session: session, permission: permission, request: request)
        }
    }

    // MARK: Feed

    /// The feed.post body for one prompt: what the person must see to decide.
    /// `host`: this Mac's install id (`context.host`), the install the phone's proof names.
    nonisolated static func postBody(session: String, permission: String, request: [String: Any], host: String) -> [String: Any] {
        if request.acpmuxIsQuestion { return questionBody(session: session, permission: permission, request: request, host: host) }
        let call = request["toolCall"] as? [String: Any] ?? [:]
        let rawTitle = call["title"] as? String ?? ""
        let title = rawTitle.secretsScrubbed.acpmuxVisible
        let kind = (call["kind"] as? String ?? "").acpmuxVisible
        let input = call["rawInput"] as? [String: Any] ?? [:]
        let rawCommand = input.acpmuxShownCommand
        let command = rawCommand.map { $0.secretsScrubbed.acpmuxVisible }
        let summary = input.acpmuxInputSummary
        // Anything cut, dropped or redacted: the phone shows it shortened (the proof covers that mark),
        // and the person may still allow it, as the Mac's own banner does with its summary (T45).
        let redacted = (rawCommand.map { $0.secretsScrubbed != $0 } ?? false)
            || rawTitle.secretsScrubbed != rawTitle
        let truncated = (command?.count ?? 0) > 8000 || title.count > 500 || kind.count > 200
            || redacted || (summary?.truncated ?? false)
        var action: [String: Any] = [
            "type": kind == "execute" ? "command" : kind == "edit" || kind == "delete" || kind == "move" ? "edit" : "tool",
            "summary": (title.isEmpty ? String(localized: "feed.bridge.summary", defaultValue: "An agent asks to run a tool", bundle: .module.inAppLanguage) : title).acpmuxCut(500),
        ]
        if !kind.isEmpty { action["tool"] = kind.acpmuxCut(200) }
        if let command, !command.isEmpty { action["command"] = command.acpmuxCut(8000) }
        if let summary { action["input"] = summary.fields }
        if truncated { action["truncated"] = true }
        let key = "acpmux:\(permission)"
        let heading = String(localized: "feed.bridge.title", defaultValue: "Allow \((title.isEmpty ? kind : title).acpmuxCut(120))?", bundle: .module.inAppLanguage)
        // Always allow too when the agent offers it, as on the Mac's own banner (T45).
        let scopes = (request["options"] as? [[String: Any]])?.acpmuxAlwaysOption == nil ? ["once"] : ["once", "always"]
        var params: [String: Any] = [
            "type": "request",
            "kind": "approve",
            "title": heading.acpmuxCut(200),
            "prompt": ["action": action, "scopes": scopes],
            // The phone reads the Mac it answers from here (FeedApproveRequest).
            "context": ["host": String(host.prefix(128)), "acp_session": String(session.prefix(128))],
            "dedupe_key": String(key.prefix(200)),
            "thread": String("acpmux:\(session)".prefix(200)),
            "poster": ["label": String(localized: "feed.bridge.poster", defaultValue: "Agent", bundle: .module.inAppLanguage)],
        ]
        if let command, !command.isEmpty { params["body"] = command.acpmuxCut(4096) }
        return ["op": "feed.post", "params": params, "idempotency_key": String(key.prefix(200)), "origin": "script"]
    }

    /// A question an agent asks (`acpmuxIsQuestion`) is never a permission (Leo 2026-10-21): it
    /// posts as a notice that names the agent and its question and opens the chat that asks,
    /// with no Allow or Deny. The person answers it in the chat.
    nonisolated static func questionBody(session: String, permission: String, request: [String: Any], host: String) -> [String: Any] {
        let call = request["toolCall"] as? [String: Any] ?? [:]
        let normalized = request.acpmuxQuestion
        let firstItem = (normalized?["items"] as? [[String: Any]])?.first
        let asked = ((call["rawInput"] as? [String: Any])?["questions"] as? [[String: Any]])?.first
        let text = (firstItem?["prompt"] as? String ?? asked?["question"] as? String ?? call["title"] as? String ?? "")
            .secretsScrubbed.acpmuxVisible.acpmuxCut(160)
        let agent = (normalized?["agent"] as? String).map { $0.acpmuxVisible.acpmuxCut(60) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? String(localized: "feed.bridge.question.agent", defaultValue: "An agent", bundle: .module.inAppLanguage)
        let key = "acpmux:\(permission)"
        let heading = text.isEmpty
            ? String(localized: "feed.bridge.question.untitled", defaultValue: "\(agent) asks a question", bundle: .module.inAppLanguage)
            : String(localized: "feed.bridge.question.title", defaultValue: "\(agent) asks: \(text)", bundle: .module.inAppLanguage)
        let params: [String: Any] = [
            "type": "notice",
            "kind": "notice",
            "title": heading.acpmuxCut(200),
            // The agent waits on the answer: push it as soon as a permission request, and let it
            // lapse with the request's 24 hours rather than a notice's week.
            "priority": "high",
            "expires_in_ms": 86_400_000,
            "context": ["host": String(host.prefix(128)), "acp_session": String(session.prefix(128))],
            "dedupe_key": String(key.prefix(200)),
            "thread": String("acpmux:\(session)".prefix(200)),
            "poster": ["label": String(localized: "feed.bridge.poster", defaultValue: "Agent", bundle: .module.inAppLanguage)],
        ]
        return ["op": "feed.post", "params": params, "idempotency_key": String(key.prefix(200)), "origin": "script"]
    }

    private func post(session: String, permission: String, request: [String: Any]) async {
        guard isSignedIn(), postedPermissions.insert(permission).inserted else { return }
        do {
            // Without this Mac's install id the phone could not name it in a proof: no post.
            guard let host = await ownInstall() else {
                postedPermissions.remove(permission)
                return logger.error("feed bridge: this Mac's install id is not known yet; \(permission, privacy: .public) not posted")
            }
            let body = Self.postBody(session: session, permission: permission, request: request, host: host)
            let reply = try await owner("v1/ops", body)
            guard let id = ((reply["value"] as? [String: Any])?["item"] as? [String: Any])?["id"] as? String else {
                postedPermissions.remove(permission)
                return logger.error("feed bridge: the owner returned no item for \(permission, privacy: .public)")
            }
            let action = ((body["params"] as? [String: Any])?["prompt"] as? [String: Any])?["action"] as? [String: Any] ?? [:]
            posted[id] = Posted(session: session, permission: permission, digest: request.acpmuxDigest,
                                shown: FeedApproveProofCheck.shownSHA256(action: action),
                                notice: (body["params"] as? [String: Any])?["type"] as? String == "notice")
            logger.info("feed bridge: posted \(id, privacy: .public) for \(permission, privacy: .public)")
        } catch {
            postedPermissions.remove(permission)
            logger.error("feed bridge: post failed for \(permission, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// The prompt was answered or ended elsewhere: the person no longer needs
    /// the feed item.
    private func withdrawResolved(in session: String) async {
        let open = posted.filter { $0.value.session == session }
        guard !open.isEmpty else { return }
        let still = Set(await pending(of: session).compactMap { $0["permissionId"] as? String })
        for (item, entry) in open where !still.contains(entry.permission) {
            posted[item] = nil
            let body: [String: Any] = ["op": "feed.cancel", "params": ["item": item, "reason": "answered_elsewhere"],
                                       "idempotency_key": "cancel:\(item)", "origin": "script"]
            _ = try? await owner("v1/ops", body)
        }
    }

    /// The owner-confirmed state of items the feed changed (`feed.item.get {confirmed: true}`):
    /// answer for every item this launch posted that the person answered.
    func itemsChanged(_ items: [FeedDaemonItem]) {
        for item in items where item.isClosed {
            guard let entry = posted.removeValue(forKey: item.id), !entry.notice else { continue }
            guard let answer = item.answer, let decision = item.approveDecision else {
                logger.info("feed bridge: \(item.id, privacy: .public) closed without an answer; nothing answered")
                continue
            }
            Task { await self.answer(item: item.id, entry: entry, decision: decision, record: answer) }
        }
    }

    enum Refusal: Error, Equatable {
        case sessionAnswer
        case ownInstall
        case byNotPlain
        case changed
        case notOffered
    }

    /// The acpmux option a decision maps to, from what the prompt offers now: Always to `allow_always`, as the Mac's banner.
    nonisolated static func option(for decision: FeedApproveDecision, offered: [[String: Any]]) -> Result<String, Refusal> {
        let id = decision.outcome == .deny ? offered.acpmuxOption(allow: false) : decision.scope == .always
            ? offered.acpmuxAlwaysOption : decision.scope == .session ? nil : offered.acpmuxOption(allow: true)
        return id.map { .success($0) } ?? .failure(.notOffered)
    }

    /// Whether `by` may answer for the person here: an install (not a session)
    /// that is not this Mac's own install.
    nonisolated static func admits(by: String, ownInstall: String?) -> Result<Void, Refusal> {
        if by.hasPrefix("session:") { return .failure(.sessionAnswer) }
        if let ownInstall, by == ownInstall { return .failure(.ownInstall) }
        let plain = (1...128).contains(by.count)
            && by.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "_.:-".unicodeScalars.contains($0) }
        return plain ? .success(()) : .failure(.byNotPlain)
    }

    private func answer(item: String, entry: Posted, decision: FeedApproveDecision, record: FeedDaemonItem.Answer) async {
        let (by, device) = (record.by ?? "", record.device ?? "")
        let own = await ownInstall()
        if case .failure(let refusal) = Self.admits(by: by, ownInstall: own) {
            return logger.error("feed bridge: \(item, privacy: .public) answered by \(by, privacy: .public) (\(device, privacy: .public)) refused: \(String(describing: refusal), privacy: .public)")
        }
        guard let now = await pending(of: entry.session).first(where: { $0["permissionId"] as? String == entry.permission }),
              let request = now["request"] as? [String: Any] else {
            return logger.info("feed bridge: \(item, privacy: .public) answered after the prompt ended; nothing answered")
        }
        guard request.acpmuxDigest == entry.digest else {
            return logger.error("feed bridge: \(item, privacy: .public): the prompt changed since it was posted; nothing answered")
        }
        let option: String
        switch Self.option(for: decision, offered: request["options"] as? [[String: Any]] ?? []) {
        case .success(let id): option = id
        case .failure(let refusal):
            return logger.error("feed bridge: \(item, privacy: .public): \(String(describing: refusal), privacy: .public); nothing answered")
        }
        if decision.outcome == .allow {
            let presence: (context: FeedApproveProofCheck.Context, keys: [String: FeedApproveProofCheck.Key])
            do { presence = try await presenceKeys() } catch {
                return logger.error("feed bridge: \(item, privacy: .public): the presence keys could not be read; nothing answered")
            }
            // The context comes from this Mac's own token: the proof must name this Mac.
            guard own == nil || presence.context.macInstall == own else {
                return logger.error("feed bridge: \(item, privacy: .public): this Mac's install changed; nothing answered")
            }
            if case .failure(let failure) = FeedApproveProofCheck.check(
                decision, by: by, item: item, shownSHA256: entry.shown, context: presence.context,
                keys: presence.keys, now: Date()) {
                return logger.error("feed bridge: \(item, privacy: .public) answered by \(by, privacy: .public) without a valid phone signature (\(String(describing: failure), privacy: .public)); nothing answered")
            }
        }
        let params: [String: Any] = [
            "sessionId": entry.session, "permissionId": entry.permission, "optionId": option,
            "_meta": ["acpmux": ["answeredBy": ["device": by, "feedItem": item]]],
        ]
        if await call("_acpmux/permission_respond", params) == nil {
            logger.error("feed bridge: acpmux refused the answer for \(item, privacy: .public)")
        } else {
            logger.info("feed bridge: answered \(entry.permission, privacy: .public) with \(option, privacy: .public) for \(by, privacy: .public) (\(device, privacy: .public))")
        }
    }
}

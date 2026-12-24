import CmuxEgress
import CmuxNextCompat
public import Foundation
import Network

/// A refusal from the acpmux daemon with its JSON-RPC code and, when the daemon names one, its
/// reason id from `data.reason` (`harness.exists`, `harness.not_removable`, `harness.secret_inline`,
/// `harness.not_found`).
public nonisolated struct AcpmuxRPCError: Error, Sendable, Equatable, LocalizedError {
    public var code: Int?
    public var name: String?
    public var message: String
    /// The folder named by a trust refusal, retained for the pane's Trust route.
    public var cwd: String?

    public init(code: Int? = nil, name: String? = nil, message: String, cwd: String? = nil) {
        self.code = code
        self.name = name
        self.message = message
        self.cwd = cwd
    }

    init(_ error: [String: Any]) {
        let data = error["data"] as? [String: Any]
        code = (error["code"] as? NSNumber)?.intValue
        name = data?["reason"] as? String ?? data?["code"] as? String
        message = error["message"] as? String ?? "acpmux request failed"
        cwd = data?["cwd"] as? String
    }

    /// The daemon does not serve the method (an older acpmux): callers fall back to the CLI.
    public var isMethodMissing: Bool { code == -32601 }
    /// No daemon answered on the socket.
    public var isUnreachable: Bool { name == Self.unreachable }
    static let unreachable = "acpmux.unreachable"
    public var errorDescription: String? { message }
}

/// The harness operations of BRING-YOUR-OWN-HARNESS (H1, H2) on the local daemon's unix socket:
/// list, add, remove (with a restorable backup), restore, doctor and the ACP Registry. Each
/// answers the result object as JSON bytes, so callers in other modules parse it with their own
/// JSON type.
public nonisolated enum AcpmuxHarnessMethod: String, Sendable, CaseIterable {
    case list = "_acpmux/harnesses"
    case add = "_acpmux/harness/add"
    case remove = "_acpmux/harness/remove"
    case restore = "_acpmux/harness/restore"
    case doctor = "_acpmux/harness/doctor"
    case registry = "_acpmux/registry"
    /// Agent CLI health (cx-ny85): version, install channel, newest version, sign-in, update command.
    case health = "_acpmux/harness/health"
    /// acpmux reads its profiles and looks on PATH again (cx-apoko: a harness the Harnesses page
    /// just installed). Running chats stay; idle pooled sessions are dropped.
    case reload = "_acpmux/reload_config"
    /// One cheap completion through the user's own harness login (hq#1957, auto-naming):
    /// `{prompt, harness?, model?, maxTokens?, timeoutMs?}` answers `{text, harness, model}`. The
    /// unix socket only; the harness CLI runs headless with no tools, MCP, hooks or session.
    case complete = "_acpmux/complete"
    case terminalTranscriptPage = "_acpmux/chat_transcript_page"
    case terminalTranscriptFind = "_acpmux/chat_transcript_find"
    /// One plain sentence for one diff hunk, kept by its content hash (acpmux `hunk_summary.rs`):
    /// `{path, patch, sessionId?}` answers `{text, key, cached}`; `{check: true, sessionId?}`
    /// answers `{ready, harness}` and runs nothing. The unix socket only.
    case hunkSummary = "_acpmux/hunk_summary"
    /// The probed models of every harness, with each model's efforts (the Chief editor's picker).
    case models = "_acpmux/models"
    /// Stores one secret in the Keychain (`cmux harness secret set ID KEY`): `{id, key, value}`
    /// answers `{item}` (`cmux-harness/<id>/<KEY>`), the name a profile reads as `keychain:NAME`.
    case secretSet = "_acpmux/harness/secret/set"
    /// Sets the icon of a profile in the user's harness folder (user 12922): `{id, icon}` (an
    /// emoji, an SF Symbol name or an agent mark id), `{id, data, ext}` (base64 png or svg bytes,
    /// copied next to the profile) or `{id, clear: true}`. Answers `{id, path, icon}`.
    case icon = "_acpmux/harness/icon"
    /// The provider accounts routing may use (Settings > Agents > Harnesses): `{family?}` answers
    /// `{accounts: [{id, family, name, home, shadowOf, signedIn, plan, email, enabled, builtin, default, key?}]}`.
    /// The unix socket only; an older daemon answers method-not-found.
    case accounts = "_acpmux/accounts"
    /// `{id, enabled?, name?}`: turns an account on or off for routing, or renames it.
    case accountSet = "_acpmux/account/set"
    /// `{id}`: the account's plan usage limits at rest, `{id, usageLimits, skipped?}` (one short-lived
    /// `codex app-server` in its folder; never one whose login may be in the keychain).
    case accountUsage = "_acpmux/account/usage"
    /// Logins done right (acpmux `server/account_sign_in.rs`; the unix socket and the app only):
    /// `{account}` or `{family, name?}` starts a sign-in, answering `{loginId, account, url, userCode?,
    /// autoUrl?, callbackPort?, needsCode, expiresAtMs, added}`.
    case accountSignIn = "_acpmux/account/sign_in"
    /// `{loginId, code?}`: waits for the approval (up to the sign-in's 15 minutes), `{signedIn, account}`.
    case accountSignInFinish = "_acpmux/account/sign_in.finish"
    /// `{loginId}`: stops a sign-in.
    case accountSignInCancel = "_acpmux/account/sign_in.cancel"
    /// `{account}`: its family's default (GitHub: `gh auth switch`).
    case accountSwitch = "_acpmux/account/switch"
    /// `{account}`: removes an added account (GitHub: `gh auth logout`).
    case accountRemove = "_acpmux/account/remove"
    /// `{account}`: the CLI's own logout in its folder; the row stays, signed out.
    case accountSignOut = "_acpmux/account/sign_out"
    /// `{}`: each provider's readiness for onboarding (`{providers: [{family, state, account?, label?}]}`).
    case accountReadiness = "_acpmux/account/readiness"
    /// `{agent, key}`: saves an API key as an agent's own login (OpenCode's key, Antigravity's Gemini key; never
    /// Claude's or Codex's, which are routes), `{saved, restarted}`.
    case agentLoginAPIKey = "_acpmux/agent_login/api_key"
    /// Adds a route (here a direct-subscription account in a folder of its own, or an API-key account).
    case routeAdd = "_acpmux/route/add"
    /// `{id}`: removes a route; acpmux keeps a backup of its file.
    case routeRemove = "_acpmux/route/remove"
    /// Lists a provider's models with the draft or saved key on the proved-person socket.
    case routeTest = "_acpmux/route/test"
    /// `{scope, routeId?}`: the route new chats of a scope (`family:<family>`) run on; none is the CLI login.
    case routeDefaultSet = "_acpmux/route/default.set"
    /// Settings > Models (cmux-tui/docs/model-connections.md): `{}` answers `ConnectionsState`
    /// `{connections, spread, order_explicit}`, this person's connections in priority order.
    case connections = "_acpmux/connections"
    /// `{ids}`: the connections' order; answers the state.
    case connectionsOrderSet = "_acpmux/connections/order.set"
    /// `{on}`: whether a thread may move to another connection serving its model; answers the state.
    case connectionsSpreadSet = "_acpmux/connections/spread.set"
    /// `{id?}` answers `{attempt, url}`: a Sign in with ChatGPT attempt whose callback listener runs.
    case chatgptBegin = "_acpmux/connections/chatgpt.begin"
    /// `{attempt}`: a long poll (up to 25 s) answering `{status, connection, error}`.
    case chatgptWait = "_acpmux/connections/chatgpt.wait"
    /// `{attempt}`: ends a sign-in attempt.
    case chatgptCancel = "_acpmux/connections/chatgpt.cancel"
    /// Requests a ChatGPT device code over the proved-person socket.
    case chatgptDeviceBegin = "_acpmux/connections/chatgpt.device.begin"
    /// Waits for the device attempt on the proved-person socket.
    case chatgptDeviceWait = "_acpmux/connections/chatgpt.device.wait"
    /// Cancels the device attempt on the proved-person socket.
    case chatgptDeviceCancel = "_acpmux/connections/chatgpt.device.cancel"
    /// Requests a subscription device code over the proved-person socket.
    case subscriptionDeviceBegin = "_acpmux/connections/subscription.begin"
    /// Waits for the subscription device attempt.
    case subscriptionDeviceWait = "_acpmux/connections/subscription.wait"
    /// Cancels the subscription device attempt.
    case subscriptionDeviceCancel = "_acpmux/connections/subscription.cancel"
    /// `{id}`: removes a connection (a ChatGPT plan revokes its refresh token first).
    case connectionsRemove = "_acpmux/connections/remove"
    /// `{provider, secret: "keychain:ITEM", label?}`: an API-key connection; never the key itself.
    case connectionsKeyAdd = "_acpmux/connections/key.add"
    /// `{provider, secret: "keychain:ITEM"}`: the key's shape, then one read of the provider (8 s), answering
    /// `{result: ok|bad_shape|bad_key|unreachable, save, message}`; never the key itself.
    case connectionsKeyCheck = "_acpmux/connections/key.check"
    /// `{account, label, secret}`: acpmux writes the key into the login Keychain itself (an item that trusts
    /// acpmux, not `/usr/bin/security`), answering `{secret: "keychain:cmux-model-key/ACCOUNT"}`.
    case connectionsSecretStore = "_acpmux/connections/secret.store"
    /// `{account}`: removes a `cmux-model-key` item (a refused add's rollback, a replaced key).
    case connectionsSecretDelete = "_acpmux/connections/secret.delete"
    /// A Claude setup token's `keychain:ITEM` reference (`{secret, label?}`) as a `claude-token` connection.
    case claudeTokenAdd = "_acpmux/connections/claude_token.add"
    /// `{label?}` answers `{attempt, url}`: acpmux runs `claude setup-token` in its own PTY (never a
    /// visible terminal) and answers its sign-in page; the token it prints is captured, not shown.
    case claudeTokenBegin = "_acpmux/connections/claude_token.begin"
    /// `{attempt}`: a long poll (up to 25 s) answering `{status, connection, error}`, as chatgpt.wait.
    case claudeTokenWait = "_acpmux/connections/claude_token.wait"
    /// `{attempt, code}`: types a code the sign-in page showed into the setup-token run.
    case claudeTokenCode = "_acpmux/connections/claude_token.code"
    /// `{attempt}`: ends a setup-token run.
    case claudeTokenCancel = "_acpmux/connections/claude_token.cancel"
    case claudeLoginStart = "_acpmux/agent_login/start"
    case claudeLoginFinish = "_acpmux/agent_login/finish"
    case claudeLoginCancel = "_acpmux/agent_login/cancel"
    case claudeLoginStatus = "_acpmux/agent_login/status"
    case claudeLoginLogout = "_acpmux/agent_login/logout"

    /// Whether acpmux requires a proved-person socket connection for this method.
    var requiresPersonProof: Bool {
        switch self {
        case .routeAdd, .routeRemove, .routeTest: true
        default: false
        }
    }

    /// Doctor starts the harness and sends one prompt; a registry refresh fetches over HTTPS; a
    /// health check runs each harness's `--version` and may ask npm and Homebrew for the newest.
    var deadline: Duration {
        switch self {
        case .doctor: .seconds(150)
        // The daemon's own limit is at most 60 s (`timeoutMs`).
        case .complete: .seconds(65)
        // A miss is one completion of at most 30 s; a kept sentence answers at once.
        case .hunkSummary: .seconds(35)
        case .registry, .health, .models: .seconds(40)
        // An endpoint add may read its models (10 s), wait on the add lock and the Keychain store (60 s).
        case .add: .seconds(90)
        case .terminalTranscriptPage, .terminalTranscriptFind, .list, .remove, .restore, .reload, .secretSet, .icon, .accounts, .accountSet, .routeRemove, .routeDefaultSet,
             .connections, .connectionsOrderSet, .connectionsSpreadSet, .chatgptCancel, .chatgptDeviceCancel, .subscriptionDeviceCancel,
             .claudeTokenCode, .claudeTokenCancel, .claudeLoginCancel, .claudeLoginStatus: .seconds(10)
        case .routeAdd, .connectionsKeyAdd, .connectionsKeyCheck, .connectionsSecretStore, .connectionsSecretDelete, .claudeTokenAdd: .seconds(20)
        case .routeTest: .seconds(15)
        // Starts the callback listener; a ChatGPT plan's removal calls the revocation endpoint.
        case .chatgptBegin, .connectionsRemove: .seconds(30)
        case .claudeLoginStart, .claudeLoginLogout: .seconds(30)
        case .chatgptDeviceBegin, .subscriptionDeviceBegin: .seconds(45)
        // The daemon waits up to 30 s for `claude setup-token` to print its sign-in page.
        case .claudeTokenBegin: .seconds(35)
        // The daemon holds a wait up to 25 s.
        case .chatgptWait, .chatgptDeviceWait, .subscriptionDeviceWait, .claudeTokenWait: .seconds(35)
        // acpmux waits for the CLI to exit or the 15 minute sign-in to expire.
        case .claudeLoginFinish: .seconds(15 * 60 + 5)
        // The daemon's own limit for one read is 15 s, after a wait for a free read.
        case .accountUsage: .seconds(40)
        // A start waits for the CLI's link (acpmux `agent_login::URL_WAIT`, 20 s); a logout runs the CLI.
        case .accountSignIn, .accountRemove, .accountSignOut: .seconds(40)
        case .accountSignInCancel, .accountSwitch, .accountReadiness, .agentLoginAPIKey: .seconds(20)
        // The daemon holds a finish until the approval or the sign-in's expiry (`agent_login::EXPIRY`, 15 min).
        case .accountSignInFinish: .seconds(16 * 60)
        }
    }
}

extension AcpmuxEnvironment {
    /// One harness operation. Throws ``AcpmuxRPCError``: a daemon refusal (an older daemon
    /// answers `isMethodMissing`), or `isUnreachable` when no daemon runs.
    public nonisolated func harness(_ method: AcpmuxHarnessMethod, params: [String: any Sendable] = [:]) async throws -> Data {
        if method.requiresPersonProof {
            return try await personHarness(method, params: params)
        }
        do {
            let result = try await AcpmuxStatusClient.call(socketPath: socketPath, method: method.rawValue, params: params,
                                                           deadline: method.deadline, detailed: true)
            return try JSONSerialization.data(withJSONObject: result)
        } catch AcpmuxStatusClient.Failure.unreachable(let detail) {
            throw AcpmuxRPCError(name: AcpmuxRPCError.unreachable, message: detail)
        }
    }

    /// One harness operation over a proved-person connection (`AcpmuxPersonLine`).
    @MainActor
    private func personHarness(_ method: AcpmuxHarnessMethod, params: [String: any Sendable]) async throws -> Data {
        let opened = await AcpmuxPersonLine.connectEnrolling(self, deadline: method.deadline)
        let line: AcpmuxPersonLine
        switch opened {
        case .success(let connected): line = connected
        case .failure(let failure):
            let detail: String = switch failure {
            case .noSocket(let path): "nothing answers on \(path)"
            case .refused(let why): why
            case .noAnswer: "the daemon did not answer in time"
            case .olderDaemon(let path): "the daemon at \(path) predates the person challenge"
            }
            throw AcpmuxRPCError(name: AcpmuxRPCError.unreachable, message: detail)
        }
        defer { line.close() }
        guard line.isPerson else {
            throw AcpmuxRPCError(
                code: -32000,
                name: "permission.person_required",
                message: line.notPersonReason?.description ?? "this app could not prove the person to acpmux"
            )
        }
        guard let result = await line.call(method.rawValue, params) else {
            if let error = line.lastError {
                throw AcpmuxRPCError(code: line.lastErrorCode, name: line.lastErrorReason, message: error)
            }
            throw AcpmuxRPCError(name: AcpmuxRPCError.unreachable, message: "the daemon did not answer in time")
        }
        return try JSONSerialization.data(withJSONObject: result)
    }

    /// One `_acpmux/complete` (`params`: `prompt`, `harness`, `model`, `maxTokens`, `timeoutMs`): its
    /// `text`, empty when the reply has none. When the named harness cannot answer here (no profile
    /// by that id, no headless mode, its CLI not installed), `fallback` is asked instead: a profile id
    /// differs per machine (`claude-cr`, a wrapper), so a caller names its preference and a fallback.
    public nonisolated func completionText(params: [String: any Sendable],
                                           fallback: [String: any Sendable]? = nil) async throws -> String {
        let data: Data
        do {
            data = try await harness(.complete, params: params)
        } catch let error as AcpmuxRPCError where fallback != nil && Self.harnessUnavailable.contains(error.name ?? "") {
            data = try await harness(.complete, params: fallback ?? [:])
        }
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return reply?["text"] as? String ?? ""
    }

    /// `_acpmux/complete` refusals that name the harness, not the request: another harness may answer.
    nonisolated static let harnessUnavailable: Set<String> = [
        "complete.unknown_harness", "complete.unsupported_harness", "complete.not_installed",
    ]

    /// `_acpmux/harness/health` (`refresh`: the daemon checks again). Named so a caller can default
    /// to it without an async closure literal default argument (crash_ratchet, cx-bsue).
    public nonisolated static func harnessHealth(_ environment: AcpmuxEnvironment, refresh: Bool) async throws -> Data {
        try await environment.harness(.health, params: ["refresh": refresh])
    }

    /// Calls `onChange` for each `_acpmux/harnesses_changed` the daemon sends (a profile file
    /// written, removed or reloaded), until the task is cancelled or the daemon closes the
    /// connection. Event-driven: one `_acpmux/watch` connection, no polling.
    public nonisolated func watchHarnesses(_ onChange: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        watchNotifications(Self.harnessesChanged) { _ in onChange() }
    }

    /// Calls `onChange` for each `_acpmux/connections.changed` (Settings > Models: an order, spread,
    /// sign-in or key change by any client), on the same kind of watch connection, with the
    /// notification's line (its `params` are the whole `ConnectionsState`). `onReady` runs only
    /// after the daemon acknowledges the watch, so a caller can safely take a fresh snapshot then.
    public nonisolated func watchConnections(onEnd: @escaping @Sendable () -> Void = {},
                                              onReady: (@Sendable () -> Void)? = nil,
                                              _ onChange: @escaping @Sendable (Data) -> Void) -> Task<Void, Never> {
        watchNotifications(Self.connectionsChanged, onEnd: onEnd, onReady: onReady, onChange)
    }

    /// `watchConnections` calling `onChange` only when the notification's `ConnectionsState`
    /// differs from the last one this watch heard. A note that repeats the state asks nothing of
    /// a caller that reads the state again on each one (the Cloud key sync); one such loop made
    /// about 540 app requests a minute against a connection that failed the same way each time.
    public nonisolated func watchConnectionChanges(onEnd: @escaping @Sendable () -> Void = {},
                                                    onReady: (@Sendable () -> Void)? = nil,
                                                    _ onChange: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let changes = ConnectionsChangeFilter()
        return watchConnections(onEnd: onEnd, onReady: onReady) { line in
            if changes.isNew(line) { onChange() }
        }
    }

    nonisolated static let harnessesChanged = "_acpmux/harnesses_changed"
    nonisolated static let connectionsChanged = "_acpmux/connections.changed"

    /// One watch connection calling `onChange` with each notification line named `method`.
    private nonisolated func watchNotifications(_ method: String, onEnd: @escaping @Sendable () -> Void = {},
                                                onReady: (@Sendable () -> Void)? = nil,
                                                _ onChange: @escaping @Sendable (Data) -> Void) -> Task<Void, Never> {
        let socketPath = socketPath
        return Task.detached {
            defer { onEnd() }
            guard let endpoint = try? AcpmuxStatusClient.unixEndpoint(socketPath) else { return }
            let connection = CmuxEgress.connection(to: endpoint, using: .tcp, site: "CmuxNextAgentPane.AcpmuxEnvironment+Harnesses")
            defer { connection.cancel() }
            await withTaskCancellationHandler {
                try? await Self.readHarnessChanges(on: connection, method: method, onReady: onReady, onChange: onChange)
            } onCancel: {
                connection.cancel()
            }
        }
    }

    private nonisolated static func readHarnessChanges(on connection: NWConnection, method: String,
                                                      onReady: (@Sendable () -> Void)?,
                                                      onChange: @escaping @Sendable (Data) -> Void) async throws {
        try await AcpmuxStatusClient.start(connection)
        let initialize: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "cmux-next-harness-settings", "version": "1"],
                       "clientCapabilities": [:]],
        ]
        // We only consume harness-change notifications. Keep the initial
        // session snapshot to one row; sending the whole watch page makes a
        // large daemon's first reply needlessly multi-megabyte.
        let watch: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "_acpmux/watch", "params": ["enabled": true, "limit": 1]]
        var payload = Data()
        for request in [initialize, watch] {
            payload += try JSONSerialization.data(withJSONObject: request)
            payload.append(0x0A)
        }
        try await AcpmuxStatusClient.send(payload, on: connection)
        var buffer = Data()
        var pendingReady = onReady
        // wakeup-allow: each pass awaits socket data; EOF, an error or cancellation ends it
        while !Task.isCancelled {
            guard let chunk = try await AcpmuxStatusClient.receive(on: connection) else { return }
            buffer += chunk
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if let ready = pendingReady, let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   frame["id"] as? Int == 2 {
                    guard frame["result"] != nil, frame["error"] == nil else { return }
                    pendingReady = nil
                    ready()
                } else if Self.isNotification(line, method) {
                    onChange(line)
                }
            }
            // A session event larger than this is not one this reader needs whole.
            if buffer.count > 4 << 20 { buffer.removeAll(keepingCapacity: true) }
        }
    }

    /// Whether `line` is a notification named `method`.
    nonisolated static func isNotification(_ line: Data, _ method: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        return object["method"] as? String == method
    }
}

/// Whether each `_acpmux/connections.changed` line names a state other than the last one seen.
/// One per watch connection: a new watch's first note is always new.
public nonisolated final class ConnectionsChangeFilter: Sendable {
    private let last = Mutex<Data?>(nil)

    public init() {}

    /// True for the first line and for each line whose `params` differ from the previous line's.
    /// A line without readable params counts as new.
    public func isNew(_ line: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let params = object["params"],
              let state = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]) else { return true }
        return last.withLock { last in
            guard state != last else { return false }
            last = state
            return true
        }
    }
}

import Foundation

/// A bounded Add account form, forwarded unchanged to the daemon's existing local route writer.
/// Rust owns route kinds, credential-reference validation and defaults; replacement is never offered.
/// A Claude setup token (`kind: claude-token`, cmux#59852) is the one exception: the page sends the
/// token itself, which is checked here, put in the Keychain and handed to acpmux by reference only
/// (`_acpmux/connections/claude_token.add`), as Settings > Models adds one. An API key comes as the
/// key itself too: it goes into the Keychain the same way and the route gets its reference. A value
/// that already is a reference (`keychain:`, `env:`, `file:`) goes through as written.
public nonisolated struct AgentPaneAddAccount: Equatable, Sendable {
    /// The kind of a Claude setup token's account (acpmux `RouteKind::ClaudeToken`).
    static let claudeTokenKind = "claude-token"
    /// The only kind that may target a remote peer/Cloud V3 session (`peer-account-add-v1`).
    static let directSubscriptionKind = "direct-subscription"

    public let id: String
    public let kind: String
    public let family: String
    public let sessionId: String?
    public let fields: [String: String]
    /// A Codex login in a shadow home of the CLI's own (`shadow: true` on `_acpmux/route/add`).
    public let shadow: Bool

    init?(params: [String: Any]?) {
        let allowed: Set<String> = ["id", "kind", "family", "name", "accountHome", "secret", "shadow", "sessionId"]
        guard var params, Set(params.keys).isSubset(of: allowed) else { return nil }
        let shadow = params.removeValue(forKey: "shadow")
        guard shadow == nil || shadow is Bool,
              let fields = params as? [String: String],
              let id = fields["id"], !id.isEmpty, id.utf8.count <= 128,
              let kind = fields["kind"], !kind.isEmpty, kind.utf8.count <= 128,
              let family = fields["family"], !family.isEmpty, family.utf8.count <= 128,
              fields.values.allSatisfy({ $0.utf8.count <= 4096 }) else { return nil }
        let sessionId = fields["sessionId"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if fields["sessionId"] != nil {
            guard let sessionId, !sessionId.isEmpty, sessionId.utf8.count <= 256,
                  kind == Self.directSubscriptionKind, fields["secret"] == nil else { return nil }
        }
        self.id = id
        self.kind = kind
        self.family = family
        self.sessionId = sessionId
        self.shadow = shadow as? Bool ?? false
        // Remote/peer sessions resolve `~/.cmux/accounts/<id>` against the peer's own home dir.
        let expanded = sessionId == nil ? Self.expandedHome(fields["accountHome"]) : [:]
        self.fields = fields.merging(expanded) { _, home in home }
    }

    /// The page offers a new login a folder of its own as `~/.cmux/accounts/<id>`: it knows no home
    /// path, and the daemon takes only an absolute one. Anything else goes through as written.
    static func expandedHome(_ home: String?, homeDirectory: String = NSHomeDirectory()) -> [String: String] {
        guard let home, home.hasPrefix("~/"), home.count > 2 else { return [:] }
        return ["accountHome": (homeDirectory as NSString).appendingPathComponent(String(home.dropFirst(2)))]
    }

    @MainActor
    func reply(in model: AgentPaneModel, keys: any ClaudeTokenStoring = AcpmuxClaudeTokenStore()) async -> [String: Any] {
        if let sessionId {
            // Owner-forwarded peer/Cloud V3 isolated subscription home only; never over a remote wire
            // and never outside this pane's active sessions.
            guard kind == Self.directSubscriptionKind, !model.transport.remoteWire,
                  model.transport.sessions.contains(sessionId) else {
                return AgentPaneModel.unsupported("account.add")
            }
        } else {
            guard !model.remoteChat else { return AgentPaneModel.unsupported("account.add") }
        }
        // The App records native input; no parameter supplied by the page can grant this.
        guard model.transport.gestures.consume() else { return AgentPaneModel.transportFailure(.gestureRequired) }
        guard let socket = model.transport.acpmuxSocket else { return AgentPaneModel.transportFailure(.noConnection) }
        if kind == Self.claudeTokenKind { return await addClaudeToken(socket: socket, keys: keys) }
        var fields = fields
        var storedKey: String?
        let provider = kind == Self.apiKeyKind ? Self.keyProviders[family] : nil
        if kind == Self.apiKeyKind, let key = fields["secret"].map(ClaudeSetupToken.withoutWhitespace), !key.isEmpty,
           !Self.isReference(key) {
            do {
                // Named for the provider, so removing the account takes its Keychain item too.
                let reference = try await keys.storeKey(key, family: provider ?? family, socket: socket)
                fields["secret"] = reference
                storedKey = reference
            } catch {
                return AgentPaneReply.failure(code: "account.failed", message: "The API key could not be stored in the Keychain.")
            }
        }
        do {
            var params: [String: any Sendable] = ["families": [family]]
            for (key, value) in fields where key != "family" { params[key] = value }
            if shadow { params["shadow"] = true }
            if kind == Self.apiKeyKind {
                // The key's own provider (a Google or xAI key is not OpenAI's), and off Cloud until the
                // person turns it on in Settings, as a key added there is.
                if let provider { params["provider"] = provider }
                params["servesCloud"] = false
            }
            let value: [String: Any]
            if let environment = await model.host.answerEnvironment(socket: socket) {
                value = try await environment.personHarnessResult(.routeAdd, params: params)
            } else {
                value = try await AcpmuxStatusClient.call(socketPath: socket, method: "_acpmux/route/add",
                                                          params: params, deadline: .seconds(20), detailed: true)
            }
            return AgentPaneReply.success(value)
        } catch let error as AcpmuxRPCError where !error.isUnreachable {
            if let storedKey { await keys.delete(storedKey, socket: socket) }
            return AgentPaneReply.failure(code: "account.failed", message: error.message)
        } catch AcpmuxStatusClient.Failure.rpc(let message) {
            // With detailed replies, a daemon refusal is AcpmuxRPCError. A local reply-size
            // failure leaves the result unknown, so keep the credential.
            return AgentPaneReply.failure(code: "account.failed", message: message)
        } catch {
            // No answer (a timeout, a dropped socket): acpmux may still write the route, so the key
            // stays. Only a refusal takes it back out.
            return AgentPaneModel.transportFailure(.noConnection)
        }
    }

    /// The kind of an API key's account (acpmux `RouteKind::DirectApiKey`).
    static let apiKeyKind = "direct-api-key"

    /// The provider a family's API key pays (acpmux `routes::PROVIDERS`); a family not listed lets
    /// acpmux infer it.
    static let keyProviders: [String: String] = [
        "claude": "anthropic", "codex": "openai", "antigravity": "google", "gemini": "google", "grok": "xai",
    ]

    /// Whether `value` names where a secret is (acpmux's credential references), not the secret.
    static func isReference(_ value: String) -> Bool {
        ["keychain:", "env:", "file:"].contains { value.hasPrefix($0) }
    }

    /// The token with all whitespace out (a terminal's wrap, padding, a zero-width space a copy added),
    /// refused with a sentence the dialog shows when it is not `claude setup-token`'s; then into the
    /// Keychain, and acpmux gets the reference with the account's name as its label. A refused add
    /// takes the Keychain item back out.
    @MainActor
    private func addClaudeToken(socket: String, keys: any ClaudeTokenStoring) async -> [String: Any] {
        guard family == "claude" else {
            return AgentPaneReply.failure(code: "account.failed", message: "A Claude setup token signs in Claude only.")
        }
        let token = ClaudeSetupToken.withoutWhitespace(fields["secret"] ?? "")
        guard ClaudeSetupToken.isValid(token) else {
            return AgentPaneReply.failure(code: "account.failed", message: Self.notAToken)
        }
        let reference: String
        do { reference = try await keys.store(token, socket: socket) } catch let error as AcpmuxRPCError {
            return AgentPaneReply.failure(code: "account.failed", message: error.message)
        } catch AcpmuxStatusClient.Failure.rpc(let message) {
            return AgentPaneReply.failure(code: "account.failed", message: message)
        } catch {
            return AgentPaneReply.failure(code: "account.failed", message: "The token could not be stored in the Keychain.")
        }
        var params: [String: any Sendable] = ["secret": reference]
        if let name = fields["name"]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            params["label"] = String(name.prefix(128))
        }
        do {
            let value = try await AcpmuxStatusClient.call(socketPath: socket, method: AcpmuxHarnessMethod.claudeTokenAdd.rawValue,
                                                          params: params, deadline: .seconds(20), detailed: true)
            return AgentPaneReply.success(value)
        } catch let error as AcpmuxRPCError {
            await keys.delete(reference, socket: socket)
            return AgentPaneReply.failure(code: "account.failed", message: error.message)
        } catch AcpmuxStatusClient.Failure.rpc(let message) {
            // A local reply-size failure is not a daemon refusal.
            return AgentPaneReply.failure(code: "account.failed", message: message)
        } catch {
            // As with an API key, the daemon may have saved the route before its reply was lost.
            return AgentPaneModel.transportFailure(.noConnection)
        }
    }

    static let notAToken = "That is not a Claude setup token. Run claude setup-token in a terminal and paste the sk-ant-oat token it prints."
}

import Foundation

extension AgentSessionAttachClient {
    /// `agent-session-prewarm` (cmux-tui `agent_session_prewarm.rs`, cmux#45953): served only on the owner's own Cloud
    /// VM, so it is no ``DaemonCapability`` case, as ``startCredentialsCapability``.
    public static let prewarmCapability = "agent-session-prewarm-v1"

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:)`` with no folder: the daemon makes the
    /// chat's own `~/chats/<id>` (the folder a no-folder start of the tab runs in) and warms the agent there. An older
    /// daemon refuses a prewarm without a folder, so none is sent to it.
    public static let prewarmChatFolderCapability = "agent-session-prewarm-chat-folder-v1"

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:claudeAuth:)`` with the start's Claude auth
    /// choice, which the machine's acpmux keys the warmed agent by: every Claude Cloud start names one, so a prewarm without it warmed
    /// an agent that start never took. An older daemon would warm the plain agent instead, so none is sent to it.
    public static let prewarmClaudeAuthCapability = "agent-session-prewarm-claude-auth-v1"

    /// ``prewarmAnswer(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:credentialConnection:claudeAuth:trustCopied:workspaceKey:)``
    /// with `trustCopied`: the daemon records the copied folder's trust (what ``trust(cwd:level:homeConfirmed:ownerLink:)`` sends
    /// for it) and warms behind it over the one call. An older daemon ignores the field and refuses the untrusted folder, so it is
    /// sent only where this is served.
    public static let prewarmTrustCapability = "agent-session-prewarm-trust-v1"

    /// ``prewarmAnswer(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:credentialConnection:claudeAuth:trustCopied:workspaceKey:)``
    /// with `workspaceKey` (and no `surface`): runs before the chat's workspace and tab exist so the agent boots beside workspace creation.
    public static let prewarmEarlyCapability = "agent-session-prewarm-early-v1"

    /// Warms the agent a coming ``start(...)`` will run on the owner's own Cloud VM, keyed by the same ``startParams`` (a different start runs cold).
    /// Saved API keys and Claude tokens prewarm only with a connection binding for withdrawal; never sent to a teammate's machine.
    public func prewarm(cwd: String?, harness: String?, ownerLink: @escaping OwnerLink, model: String? = nil, permissionMode: String? = nil,
                        startMode: String? = nil, credentials: [String: String]? = nil, launchEndpoint: LaunchEndpoint? = nil,
                        credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil) async throws -> Bool {
        try await prewarmAnswer(cwd: cwd, harness: harness, ownerLink: ownerLink, model: model, permissionMode: permissionMode, startMode: startMode,
                                credentials: credentials, launchEndpoint: launchEndpoint, credentialConnection: credentialConnection, claudeAuth: claudeAuth).accepted
    }

    /// ``prewarm(cwd:harness:ownerLink:model:permissionMode:startMode:credentials:launchEndpoint:credentialConnection:claudeAuth:)``, answering
    /// also whether the daemon recorded the copied folder's trust (`trustCopied`, ``prewarmTrustCapability``): `trusted` is false for any
    /// prewarm that was not sent, was refused or did not carry it, and the caller then records the trust itself.
    /// When `workspaceKey` is non-nil (``prewarmEarlyCapability``), omits `surface` and keys the prewarm by `workspace_key` so it can
    /// overlap with workspace and tab creation for an explicit `cwd`.
    public func prewarmAnswer(cwd: String?, harness: String?, ownerLink: @escaping OwnerLink, model: String? = nil, permissionMode: String? = nil,
                              startMode: String? = nil, credentials: [String: String]? = nil, launchEndpoint: LaunchEndpoint? = nil,
                              credentialConnection: String? = nil, claudeAuth: ClaudeAuth? = nil, trustCopied: Bool = false,
                              workspaceKey: String? = nil) async throws -> (accepted: Bool, trusted: Bool) {
        let needsBinding = Self.needsKeyWithdrawal(launchEndpoint, credentials) || credentials?["ANTHROPIC_AUTH_TOKEN"] != nil || credentials?["CLAUDE_CODE_OAUTH_TOKEN"] != nil
        let isEarly = workspaceKey != nil
        guard mode == .attach, launchEndpoint == nil, !needsBinding || credentialConnection?.contains(":") == true,
              !trustCopied || cwd != nil, !isEarly || (cwd != nil && workspaceKey?.isEmpty == false) else { return (false, false) }
        let (transport, served, callerOwnsVM) = try await ownedConnection(ownerLink) { served in
            guard served.start, model == nil || served.model else {
                throw AgentSessionAttachError(code: Self.startUnsupported, message: "the daemon does not serve this start")
            }
        }
        guard callerOwnsVM, served.prewarm, cwd != nil || served.prewarmChatFolder,
              !Self.needsSubscriptionCapability(credentials) || served.subscriptionCredentials,
              !needsBinding || (served.boundCredentials && served.credentialReattach),
              claudeAuth == nil || (credentials == nil && served.vmKind && served.prewarmClaudeAuth),
              !isEarly || served.prewarmEarly else { return (false, false) }
        let connection = credentialConnection.map { served.boundCredentials ? $0 : String($0.prefix(while: { $0 != ":" })) }
        var params = Self.startParams(cwd: cwd, harness: harness, homeConfirmed: false, personKey: nil,
                                      servesKeyedReason: served.keyedReason, callerOwnsVM: callerOwnsVM, servesVMKind: served.vmKind,
                                      model: model, servesModel: served.model, servesPermissionMode: served.permissionMode, permissionMode: permissionMode,
                                      startMode: startMode, servesStartMode: served.startMode,
                                      servesCredentials: served.credentials, credentials: credentials, servesBoundCredentials: served.boundCredentials,
                                      servesEndpointCredentials: served.endpointCredentials, launchEndpoint: launchEndpoint,
                                      credentialConnection: served.credentialReattach ? connection : nil, claudeAuth: claudeAuth)
        let sendsTrust = trustCopied && served.prewarmTrust
        if sendsTrust { params["trust_copied"] = true }
        if let workspaceKey { params["workspace_key"] = workspaceKey }
        let data = try await call("agent-session-prewarm", params, timeout: requestTimeout, on: transport, includeSurface: !isEarly)
        let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (answer?["accepted"] as? Bool == true, sendsTrust && answer?["trusted"] as? Bool == true)
    }
}

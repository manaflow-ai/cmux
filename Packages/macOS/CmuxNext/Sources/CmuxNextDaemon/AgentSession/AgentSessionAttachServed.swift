import Foundation

/// Capabilities advertised by a daemon's `identify` for ``AgentSessionAttachClient``.
struct AgentSessionAttachServed: Sendable {
    /// `agent-session-start-v1`.
    var start = false
    /// `agent-session-start-no-cwd-v1`.
    var startNoCwd = false
    /// `agent-session-trust-v1`.
    var trust = false
    /// `agent-session-start-keyed-reason-v1`.
    var keyedReason = false
    /// `agent-session-start-vm-kind-v1`.
    var vmKind = false
    /// `agent-session-start-model-v1`.
    var model = false
    /// `agent-session-start-permission-mode-v1`.
    var permissionMode = false
    /// `agent-session-start-mode-v1`.
    var startMode = false
    /// `agent-session-start-credentials-v1`.
    var credentials = false
    /// `agent-session-start-codex-credentials-v1`.
    var codexCredentials = false
    var endpointCredentials = false
    var subscriptionCredentials = false
    var credentialReattach = false
    var boundCredentials = false
    var credentialWithdrawal = false
    var claudeMachineLogin = false
    var claudeTeamRoute = false
    /// ``AgentSessionAttachClient/startHostedMcpCapability``.
    var hostedMcp = false
    /// `agent-session-trust-vm-kind-v1`.
    var trustVMKind = false
    /// ``AgentSessionAttachClient/prewarmCapability``.
    var prewarm = false
    /// ``AgentSessionAttachClient/prewarmChatFolderCapability``.
    var prewarmChatFolder = false
    /// ``AgentSessionAttachClient/prewarmClaudeAuthCapability``.
    var prewarmClaudeAuth = false
    /// ``AgentSessionAttachClient/prewarmTrustCapability``.
    var prewarmTrust = false
    /// ``AgentSessionAttachClient/prewarmEarlyCapability``.
    var prewarmEarly = false
    /// `agent-session-children-v1`.
    var children = false
    /// `agent-session-fork-v1`.
    var fork = false
    /// `agent-session-fork-live-v1`.
    var forkLive = false
    /// `agent-session-side-v1`.
    var side = false
    /// `agent-session-presence-v1`.
    var presence = false
    /// `agent-session-attention-v1`.
    var attention = false
    /// `agent-session-folders-v1`.
    var folders = false
    /// `agent-session-settings-v1`.
    var settings = false
    /// `agent-session-login-v1`.
    var login = false
    /// `agent-session-login-machine-v1`.
    var loginMachine = false
    var loginSettings = false
    /// `agent-session-content-v1`.
    var content = false
    /// `agent-session-context-v1`.
    var context = false
    /// `agent-session-steer-v1`.
    var steer = false
    /// `agent-session-queue-decision-v1`.
    var queueDecision = false
    /// `agent-session-btw-v1`.
    var btw = false
    /// `agent-session-page-bytes-v1`.
    var pageBytes = false
    /// `agent-session-host-call-v1` (cmux#66086).
    var hostCall = false
    /// `agent-session-visible-v1`.
    var visible = false
    /// The home folder of the daemon's user, where it says it.
    var home: String?
    /// The daemon boot that answered.
    var generation: DaemonGeneration?

    init() {}

    init(supports: (String) -> Bool, isAttach: Bool, files: String? = nil, generation: DaemonGeneration? = nil) {
        self.generation = generation
        self.home = AgentSessionShowOnly.home(holding: files)
        self.start = supports(DaemonCapability.agentSessionStart.rawValue)
        self.startNoCwd = supports(DaemonCapability.agentSessionStartNoCwd.rawValue)
        self.trust = supports(DaemonCapability.agentSessionTrust.rawValue)
        self.keyedReason = supports(DaemonCapability.agentSessionStartKeyedReason.rawValue)
        self.vmKind = supports(DaemonCapability.agentSessionStartVMKind.rawValue)
        self.model = supports(DaemonCapability.agentSessionStartModel.rawValue)
        self.permissionMode = supports(DaemonCapability.agentSessionStartPermissionMode.rawValue)
        self.startMode = supports(DaemonCapability.agentSessionStartMode.rawValue)
        self.credentials = supports(AgentSessionAttachClient.startCredentialsCapability)
        self.codexCredentials = supports(AgentSessionAttachClient.startCodexCredentialsCapability)
        self.endpointCredentials = supports(AgentSessionAttachClient.startEndpointCredentialsCapability)
        self.subscriptionCredentials = supports(AgentSessionAttachClient.startSubscriptionCredentialsCapability)
        self.credentialReattach = supports(AgentSessionAttachClient.credentialReattachCapability)
        self.boundCredentials = supports(AgentSessionAttachClient.boundCredentialsCapability)
        self.credentialWithdrawal = supports(AgentSessionAttachClient.credentialWithdrawalCapability)
        self.claudeMachineLogin = supports(AgentSessionAttachClient.startClaudeMachineLoginCapability)
        self.claudeTeamRoute = supports(AgentSessionAttachClient.startClaudeTeamRouteCapability)
        self.hostedMcp = supports(AgentSessionAttachClient.startHostedMcpCapability)
        self.trustVMKind = supports(DaemonCapability.agentSessionTrustVMKind.rawValue)
        self.prewarm = supports(AgentSessionAttachClient.prewarmCapability)
        self.prewarmChatFolder = supports(AgentSessionAttachClient.prewarmChatFolderCapability)
        self.prewarmClaudeAuth = supports(AgentSessionAttachClient.prewarmClaudeAuthCapability)
        self.prewarmTrust = supports(AgentSessionAttachClient.prewarmTrustCapability)
        self.prewarmEarly = supports(AgentSessionAttachClient.prewarmEarlyCapability)
        self.children = supports(DaemonCapability.agentSessionChildren.rawValue)
        self.fork = supports(DaemonCapability.agentSessionFork.rawValue)
        self.forkLive = supports(DaemonCapability.agentSessionForkLive.rawValue)
        self.side = supports(DaemonCapability.agentSessionSide.rawValue)
        self.presence = supports(DaemonCapability.agentSessionPresence.rawValue)
        self.attention = supports(DaemonCapability.agentSessionAttention.rawValue)
        self.folders = supports(DaemonCapability.agentSessionFolders.rawValue)
        self.settings = supports(DaemonCapability.agentSessionSettings.rawValue)
        self.login = supports(DaemonCapability.agentSessionLogin.rawValue)
        self.loginMachine = supports(DaemonCapability.agentSessionLoginMachine.rawValue)
        self.loginSettings = supports(DaemonCapability.agentSessionLoginSettings.rawValue)
        self.content = supports(DaemonCapability.agentSessionContent.rawValue)
        self.context = supports(DaemonCapability.agentSessionContext.rawValue)
        self.steer = supports(DaemonCapability.agentSessionSteer.rawValue)
        self.queueDecision = supports(DaemonCapability.agentSessionQueueDecision.rawValue)
        self.btw = supports(DaemonCapability.agentSessionBtw.rawValue)
        self.pageBytes = supports(DaemonCapability.agentSessionPageBytes.rawValue)
        self.visible = supports(DaemonCapability.agentSessionVisible.rawValue)
        self.hostCall = isAttach && supports(DaemonCapability.agentSessionHostCall.rawValue)
    }
}

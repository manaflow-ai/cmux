public import CmuxNextDaemon

/// Turn-store and sidebar-mapping hooks injected into `CmuxNextWorkspaceNaming` so it stays at the core layer without importing `CmuxNextBridge`.
@MainActor
public struct WorkspaceNamingBridge {
    public var activityChat: @MainActor (AgentSessionRef, _ limit: Int) -> (title: String?, prompts: [String])
    public var sessionName: @MainActor (AgentSessionRef) -> String?
    public var displayName: @MainActor (AgentSessionRef) -> String?
    public var formerNames: @MainActor (AgentSessionRef) -> [String]
    public var namesAreRemote: @MainActor (AgentSessionRef) -> Bool
    public var detailPrompt: @MainActor (AgentSessionRef) -> String?
    public var generatedTitle: @MainActor (AgentSessionRef) -> String?
    public var title: @MainActor (AgentSessionRef) -> String?
    public var promptGist: @MainActor (_ text: String, _ requiringTitleHeader: Bool) -> String?
    public var isSessionNamed: @MainActor (_ workspaceName: String, _ sessionName: String?, _ displayName: String?, _ formerSessionNames: [String]) -> Bool
    public var isFormerSessionName: @MainActor (_ workspaceName: String, _ sessionName: String?, _ displayName: String?, _ formerSessionNames: [String]) -> Bool
    public var agentRowTitle: @MainActor (_ workspaceTitle: String, _ workspaceName: String, _ workspaceNameSource: WorkspaceNameSource, _ workspaceNameRevision: UInt64, _ explicitWorkspaceTitle: String?, _ sessionName: String?, _ displayName: String?, _ formerSessionNames: [String], _ chatTitle: String?, _ explicitChatTitle: String?, _ taskSummary: String?) -> String
    public var shortSessionName: @MainActor (String?) -> String?
    public var faceTab: @MainActor (WorkspaceModel, _ selectedTab: (PaneModel) -> String?, _ newTabPages: Set<String>) -> TabModel?
    public var frontTab: @MainActor (WorkspaceModel, _ selectedTab: (PaneModel) -> String?) -> TabModel?
    public var homeShellName: @MainActor (_ title: String?, _ workspace: WorkspaceModel, _ label: String?, _ face: TabModel?, _ onThisMac: Bool) -> String?

    public init(
        activityChat: @escaping @MainActor (AgentSessionRef, Int) -> (title: String?, prompts: [String]),
        sessionName: @escaping @MainActor (AgentSessionRef) -> String?,
        displayName: @escaping @MainActor (AgentSessionRef) -> String?,
        formerNames: @escaping @MainActor (AgentSessionRef) -> [String],
        namesAreRemote: @escaping @MainActor (AgentSessionRef) -> Bool,
        detailPrompt: @escaping @MainActor (AgentSessionRef) -> String?,
        generatedTitle: @escaping @MainActor (AgentSessionRef) -> String?,
        title: @escaping @MainActor (AgentSessionRef) -> String?,
        promptGist: @escaping @MainActor (String, Bool) -> String?,
        isSessionNamed: @escaping @MainActor (String, String?, String?, [String]) -> Bool,
        isFormerSessionName: @escaping @MainActor (String, String?, String?, [String]) -> Bool,
        agentRowTitle: @escaping @MainActor (String, String, WorkspaceNameSource, UInt64, String?, String?, String?, [String], String?, String?, String?) -> String,
        shortSessionName: @escaping @MainActor (String?) -> String?,
        faceTab: @escaping @MainActor (WorkspaceModel, (PaneModel) -> String?, Set<String>) -> TabModel?,
        frontTab: @escaping @MainActor (WorkspaceModel, (PaneModel) -> String?) -> TabModel?,
        homeShellName: @escaping @MainActor (String?, WorkspaceModel, String?, TabModel?, Bool) -> String?
    ) {
        self.activityChat = activityChat; self.sessionName = sessionName; self.displayName = displayName
        self.formerNames = formerNames; self.namesAreRemote = namesAreRemote; self.detailPrompt = detailPrompt
        self.generatedTitle = generatedTitle; self.title = title; self.promptGist = promptGist
        self.isSessionNamed = isSessionNamed; self.isFormerSessionName = isFormerSessionName
        self.agentRowTitle = agentRowTitle; self.shortSessionName = shortSessionName
        self.faceTab = faceTab; self.frontTab = frontTab; self.homeShellName = homeShellName
    }
}

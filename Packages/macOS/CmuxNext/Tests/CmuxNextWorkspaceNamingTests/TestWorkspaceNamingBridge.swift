import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextWorkspaceNaming

extension WorkspaceNamingBridge {
    @MainActor
    static func live(turns: AgentTurnStateStore = .shared, sidebar: SidebarMapping = .shared) -> WorkspaceNamingBridge {
        WorkspaceNamingBridge(
            activityChat: { s, limit in
                let prompts = Array(turns.timeline(for: s).events.reversed().lazy.filter { $0.kind == .prompt }.compactMap(\.text).prefix(limit).reversed())
                return (turns.namesAreRemote(s) ? nil : turns.generatedTitle(for: s), prompts)
            },
            sessionName: { turns.sessionName(for: $0) },
            displayName: { turns.displayName(for: $0) },
            formerNames: { turns.formerNames(for: $0) },
            namesAreRemote: { turns.namesAreRemote($0) },
            detailPrompt: { turns.detail(for: $0)?.prompt },
            generatedTitle: { turns.generatedTitle(for: $0) },
            title: { turns.title(for: $0) },
            promptGist: { AgentTurnStates.promptGist($0, requiringTitleHeader: $1) },
            isSessionNamed: { SidebarMapping.isSessionNamed($0, sessionName: $1, displayName: $2, formerSessionNames: $3) },
            isFormerSessionName: { SidebarMapping.isFormerSessionName($0, sessionName: $1, displayName: $2, formerSessionNames: $3) },
            agentRowTitle: {
                SidebarMapping.agentRowTitle(
                    workspaceTitle: $0, workspaceName: $1, workspaceNameSource: $2, workspaceNameRevision: $3,
                    explicitWorkspaceTitle: $4, sessionName: $5, displayName: $6, formerSessionNames: $7,
                    chatTitle: $8, explicitChatTitle: $9, taskSummary: $10)
            },
            shortSessionName: { SidebarMapping.shortSessionName($0) },
            faceTab: { sidebar.faceTabs($0, selectedTab: $1, newTabPages: $2).face },
            frontTab: { sidebar.frontTab($0, selectedTab: $1) },
            homeShellName: { SidebarMapping.homeShellName($0, workspace: $1, label: $2, face: $3, home: $4 ? sidebar.home : nil) }
        )
    }
}

extension WorkspaceAutoNameReader {
    @MainActor
    init(enabled: @escaping @MainActor () -> Bool, isNewTabPage: @escaping @MainActor (TabModel) -> Bool,
         livePage: @escaping @MainActor (TabModel) -> LivePage?, incognitoTitle: @escaping @MainActor (TabModel) -> String??,
         terminal: @escaping @MainActor (TabModel) -> NewWorkspaceName.Tab, turns: AgentTurnStateStore = .shared,
         hold: WorkspaceAutoNameHold, allowsLegacyDefaults: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in true },
         homeShellTitle: @escaping @MainActor (WorkspaceModel) -> String? = { _ in nil },
         onThisMac: @escaping @MainActor (WorkspaceModel) -> Bool = { _ in false }) {
        self.init(enabled: enabled, isNewTabPage: isNewTabPage, livePage: livePage, incognitoTitle: incognitoTitle,
                  terminal: terminal, bridge: .live(turns: turns), hold: hold, allowsLegacyDefaults: allowsLegacyDefaults,
                  homeShellTitle: homeShellTitle, onThisMac: onThisMac)
    }
}

extension WorkspaceActivityName {
    @MainActor
    static func read(_ workspace: WorkspaceModel, turns: AgentTurnStateStore, page: (TabModel) -> String?) -> WorkspaceActivityName {
        read(workspace, bridge: .live(turns: turns), page: page)
    }
}

extension WorkspaceActivityNameActions {
    @MainActor
    convenience init(host: any WorkspaceActivityNameHost, turns: AgentTurnStateStore = .shared) {
        self.init(host: host, bridge: .live(turns: turns))
    }
}

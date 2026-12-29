public import CmuxNextDaemon

/// The agent and model this Mac's New Tab page picked last (`newTab.lastAgent` and
/// `newTab.lastPicks`, Mac-local), as the iPhone host hands them to acpmux
/// (`_acpmux/new_chat_picks_set`): a phone's New Agent Chat starts where this Mac's does.
public struct NewChatPicks: Sendable, Equatable {
    /// The agent last picked (no model).
    public var lastAgent: String?
    /// The harness and model picked last, anywhere and per folder, and This Mac's permission mode per agent
    /// (``AgentPaneLastPicks/newChatModes`` `local`).
    public var picks: AgentPaneLastPicks?
    /// The folder of the chat last picked and started on This Mac (`newTab.startedProject`): a phone's New
    /// Agent Chat opens there, as this Mac's New Tab does.
    public var startedFolder: String?

    public init(lastAgent: String? = nil, picks: AgentPaneLastPicks? = nil, startedFolder: String? = nil) {
        self.lastAgent = lastAgent
        self.picks = picks
        self.startedFolder = startedFolder
    }

    /// What this Mac's New Tab remembers (nil: nothing).
    @MainActor
    public init(memory: (any NewTabChoiceMemoryReading)?) {
        self.init(lastAgent: memory?.agent, picks: memory?.picks, startedFolder: memory?.startedProject)
    }

    /// This Mac's permission mode per agent (`harness → mode id`).
    var localModes: [String: String] { picks?.newChatModes?["local"] ?? [:] }

    var isEmpty: Bool {
        lastAgent == nil && picks?.global == nil && (picks?.folders.isEmpty ?? true) && (picks?.harnesses.isEmpty ?? true)
            && startedFolder == nil && localModes.isEmpty
    }

    /// `_acpmux/new_chat_picks_set` params: `{lastAgent?, global?, folders, harnesses, startedFolder?, modes?}` (the
    /// newest 50 folders; `harnesses`: the model last picked on each harness, oldest first, so a phone's chat on a
    /// harness starts on it, cmux#74125; `startedFolder` and `modes`: the folder and This Mac's mode per agent a
    /// phone's New Agent Chat opens with).
    var params: [String: Any] {
        var out: [String: Any] = [:]
        if let lastAgent { out["lastAgent"] = lastAgent }
        if let global = picks?.global { out["global"] = ["harness": global.harness, "model": global.model] }
        out["folders"] = (picks?.folders ?? []).suffix(AgentPaneLastPicks.maxFolders).map {
            ["folder": $0.folder, "harness": $0.harness, "model": $0.model]
        }
        out["harnesses"] = (picks?.harnesses ?? []).suffix(AgentPaneLastPicks.maxHarnesses).map {
            ["harness": $0.harness, "model": $0.model]
        }
        if let startedFolder { out["startedFolder"] = startedFolder }
        if !localModes.isEmpty {
            out["modes"] = localModes.sorted { $0.key < $1.key }.map { ["harness": $0.key, "mode": $0.value] }
        }
        return out
    }
}

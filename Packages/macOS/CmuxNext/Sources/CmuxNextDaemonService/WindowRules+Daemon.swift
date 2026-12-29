public import CmuxNextDaemon
public import CmuxNextWindowRules

extension WindowRules.ClosingTab {
    @MainActor public init(_ tab: TabModel, page: Bool = false, newTabPage: Bool = false, unsentDraft: Bool = false,
                           agentAtWork: Bool, statusWorking: Bool = false) {
        let kind = switch tab.kind {
        case .pty: "pty"
        case .browser: "browser"
        default: "other"
        }
        self.init(kind: kind, dead: tab.dead, url: tab.url, agent: tab.agent?.agent, page: page,
                  newTabPage: newTabPage, unsentDraft: unsentDraft, agentAtWork: agentAtWork, statusWorking: statusWorking)
    }
}

extension WindowRules.Reads {
    /// Whether the close's question is known before the daemon's read: an agent at work in a closing terminal (with
    /// `warnAgent`; `agents` lists them whatever the setting says), or a read terminal known to run a program in front
    /// (`close::runs_known_program`).
    @MainActor public func knownToAsk(_ tabs: [TabModel], _ warnings: WindowRules.Warnings) -> Bool {
        let facts = tabs.map { tab in
            ProgramFacts(commandSinceMs: tab.commandSinceMs, inUseSinceMs: tab.inUseSinceMs, promptSinceMs: tab.promptSinceMs,
                         agentDone: tab.agent.map { $0.state == .done }, programStatus: !tab.programStatus.isEmpty)
        }
        return knownToAsk(facts: facts, warnings)
    }
}

extension WindowRules.ClosedFacts {
    public nonisolated init(_ item: ClosedItem, machine: String) {
        self.init(kind: item.kind.rawValue, grouped: item.group != nil,
                  tabs: item.tabs.map { Tab(kind: $0.kind, empty: $0.empty, page: $0.page != nil, url: $0.url) },
                  machine: machine)
    }
}

extension WindowRules.OwnerFacts {
    /// `recordedWindow`: this app's window the item's record names; `recordedOpen`: whether the
    /// registry knows it open (nil: unknown); `workspaceWindow`: the window listing its workspace;
    /// `shownHere`: the window Cmd-Shift-T is pressed in shows its live workspace.
    public nonisolated init(kind: ClosedItem.Kind, local: Bool, recordedWindow: String?, recordedOpen: Bool?, workspaceWindow: String?,
                            shownHere: Bool = false) {
        self.init(kindRawValue: kind.rawValue, local: local, recordedWindow: recordedWindow, recordedOpen: recordedOpen,
                  workspaceWindow: workspaceWindow, shownHere: shownHere)
    }
}

extension WindowRules.RecordedItem {
    public nonisolated init(id: String, kind: ClosedItem.Kind?, pane: String?, tabs: Int) {
        self.init(id: id, kindRawValue: kind?.rawValue, pane: pane, tabs: tabs)
    }
}

extension WindowRules {
    /// ``launchLanding(last:workspaceLive:tab:)`` for the relaunch's front saved window `record`, `workspace` the live
    /// tree's lookup.
    @MainActor
    public func launchLanding(front record: WindowRecord, workspace: (String) -> WorkspaceModel?) -> LaunchLanding? {
        struct Saved: Encodable { var dead, relaunch: Bool }
        struct Live: Encodable { var home: Bool; var tab: Saved? }
        struct Facts: Encodable { var page, workspace, pane, tab: String?; var live: Live? }
        struct Landing: Decodable { var kind: String; var why: String?; var workspace: String?; var pane: String?; var tab: String? }
        struct Reply: Decodable { var landing: Landing? }
        let id = record.workspaceKey?.rawValue, pane = id.flatMap { record.focusedPanes[$0] } ?? record.focusedPane
        let tab = pane.flatMap { record.selectedTabs[$0] }
        let live = id.flatMap(workspace).map { live in
            let saved = live.screens.lazy.flatMap(\.panes).first { $0.id == pane }?.tabs.first { $0.id == tab }
            return Live(home: live.isAnyHome, tab: saved.map { Saved(dead: $0.dead, relaunch: $0.relaunch != nil) })
        }
        let facts = Facts(page: record.page, workspace: id, pane: pane, tab: tab, live: live)
        guard let landing = call("window_launch_front_landing", facts, as: Reply.self)?.landing else { return nil }
        if landing.kind == "workspace", let workspace = landing.workspace {
            return .workspace(workspace, pane: landing.pane, tab: landing.tab)
        }
        return landing.kind == "home" ? .home(why: landing.why ?? "") : nil
    }

    /// Whether the launch window keeps what it drew from a launch snapshot the live daemon read as stale.
    public nonisolated func launchKeepsDrawn(shown: String?, page: String?, front: WindowRecord?, isLive: (String) -> Bool) -> Bool {
        guard let shown, let front, isLive(shown) else { return false }
        return front.workspaceKey?.rawValue == shown && front.page == page
    }
}

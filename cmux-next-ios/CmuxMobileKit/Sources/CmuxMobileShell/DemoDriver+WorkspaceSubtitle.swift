#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileWorkspaces
import Foundation

/// `-cmux-mobile-demo ws-subtitle-*`: the cmux workspace's tab overview with its title and the line
/// under it (`WorkspaceSubtitle`) in each state, for screenshots and its UI test. Pick a prototype with
/// `-devswitch.workspace.subtitle status|place|counts|plain`.
///
/// - `ws-subtitle-quiet`: no agent running: the Mac and the tab count.
/// - `ws-subtitle-agents`: a Codex chat added; one agent waiting for permission, two working (4 tabs).
/// - `ws-subtitle-long`: a long workspace name on a long-named Mac, with 42 tabs and agents.
/// - `ws-subtitle-one`: a single tab.
/// - `ws-subtitle-mac-offline`: the workspace's Mac offline (said once it has lasted 10 s, the quiet bound).
/// - `ws-subtitle-live`: opens quiet, then a tab opens, an agent starts working, one waits, about 2.5 s
///   apart, then the Mac goes offline (said 10 s later) and comes back 13 s after: the line follows
///   each without a navigation.
extension DemoDriver {
    nonisolated static let workspaceSubtitleNames: Set<String> = [
        "ws-subtitle-quiet", "ws-subtitle-agents", "ws-subtitle-long", "ws-subtitle-one",
        "ws-subtitle-mac-offline", "ws-subtitle-live",
    ]

    func workspaceSubtitle(_ name: String) async {
        let store = shell.store
        guard let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) else { return }
        setSubtitleAgents(waiting: 0, working: 0)
        switch name {
        case "ws-subtitle-agents":
            store.workspaces[w].tabs.append(WorkspaceTab(id: "t-sub-codex", kind: .agent, title: "Codex", harness: "codex"))
            setSubtitleAgents(waiting: 1, working: 2)
        case "ws-subtitle-long":
            store.workspaces[w].title = "cmux-next iOS workspace subtitle prototypes and review"
            setSubtitleMac(name: "Abdulaziz's MacBook Pro (16-inch, 2026)")
            var tabs = store.workspaces[w].tabs
            for i in tabs.count..<42 {
                tabs.append(WorkspaceTab(id: "t-sub-\(i)", kind: .terminal, title: "zsh \(i)"))
            }
            store.workspaces[w].tabs = tabs
            setSubtitleAgents(waiting: 2, working: 3)
        case "ws-subtitle-one":
            store.workspaces[w].tabs = Array(store.workspaces[w].tabs.prefix(1))
        case "ws-subtitle-mac-offline":
            setSubtitleAgents(waiting: 1, working: 0)
            setSubtitleMac(online: false)
        default:
            break
        }
        store.requestOpen(tabID: store.workspaces[w].tabs.first?.id ?? "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        await pause(1.5)
        WorkspaceDemoDirector.shared.post(.showGrid(true))
        guard name == "ws-subtitle-live" else { return }
        await pause(3.0)
        if let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) {
            store.workspaces[w].tabs.append(WorkspaceTab(id: "t-sub-live", kind: .terminal, title: "zsh 2"))
        }
        await pause(2.5)
        setSubtitleAgents(waiting: 0, working: 1)
        await pause(2.5)
        setSubtitleAgents(waiting: 1, working: 1)
        await pause(2.5)
        setSubtitleMac(online: false)
        // The line names the Mac offline once that has lasted the quiet bound (10 s).
        await pause(13.0)
        setSubtitleMac(online: true)
    }

    /// The first `waiting` agent tabs (agent chats, then terminals running one) wait for
    /// permission, the next `working` work, the rest idle.
    private func setSubtitleAgents(waiting: Int, working: Int) {
        let store = shell.store
        guard let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) else { return }
        var tabs = store.workspaces[w].tabs
        var agentIndex = 0
        for i in tabs.indices where tabs[i].kind == .agent || tabs[i].harness != nil {
            tabs[i].agentStatus = agentIndex < waiting ? .waiting : agentIndex < waiting + working ? .working : nil
            tabs[i].waitingFor = agentIndex < waiting ? .permission : nil
            agentIndex += 1
        }
        // The mock workspace has fewer agents than a scene asks for: terminals run the rest.
        for i in tabs.indices where agentIndex < waiting + working && tabs[i].kind == .terminal && tabs[i].harness == nil {
            tabs[i].harness = "codex"
            tabs[i].agentStatus = agentIndex < waiting ? .waiting : .working
            agentIndex += 1
        }
        store.workspaces[w].tabs = tabs
    }

    private func setSubtitleMac(name: String? = nil, online: Bool? = nil) {
        let store = shell.store
        guard let macID = store.workspace(id: "ws-cmux")?.macID else { return }
        var teams = store.teams
        for t in teams.indices {
            for m in teams[t].macs.indices where teams[t].macs[m].id == macID {
                if let name { teams[t].macs[m].name = name }
                if let online { teams[t].macs[m].isOnline = online }
            }
        }
        store.teams = teams
    }
}
#endif

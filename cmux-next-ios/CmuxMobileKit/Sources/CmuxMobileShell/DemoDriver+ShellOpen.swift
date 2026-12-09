#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// I20 scenes (`-cmux-mobile-demo shell-open-*`, `shell-ended`): a workspace focused on a terminal
/// opens while the Mac's `list-workspaces` trees arrive as a real Mac sends them, each one mapped
/// by the app's own `DaemonTree` into the store, with the Mac's data phase moved as `LiveCoordinator`
/// moves it. The Mac's lazy start lists a plain shell of a workspace nobody shows `dead` with
/// `relaunch.on_show` until the phone's attach starts it; the phone used to flash "The shell
/// ended." for it. `shell-ended` is the real end: "Process exited" in the top toast with Restart Shell Here, no card;
/// Restart Shell Here starts the shell again (the Mac's next tree lists it running) and the line goes.
/// `agent-tab-closed` is an open agent chat whose tab closes on the Mac: it goes back, no card.
extension DemoDriver {
    /// Launched by `-cmux-mobile-demo` (the UI tests) only: not in `names`, the Developer settings'
    /// demo list, whose one-line set every lane that adds a demo edits.
    nonisolated static let shellOpenNames: Set<String> = ["shell-open-parked", "shell-open-cold", "shell-open-slow", "shell-ended",
                                                          "agent-tab-closed"]

    /// The focused terminal `s1` of workspace `ws-shell`, as the Mac lists it.
    enum ShellOpenTerminal {
        case parked, starting, running, ended

        var json: String {
            let base = #""surface":1,"kind":"pty","title":"zsh","cwd":"/Users/me/src/api""#
            switch self {
            case .parked: return #"{\#(base),"dead":true,"terminal_state":"exited","relaunch":{"cwd":"/Users/me/src/api","on_show":true}}"#
            case .starting: return #"{\#(base),"dead":false,"terminal_state":"respawning"}"#
            case .running: return #"{\#(base),"dead":false,"terminal_state":"running"}"#
            case .ended: return #"{\#(base),"dead":true,"terminal_state":"exited","end":{"kind":"exit","code":0}}"#
            }
        }
    }

    static let shellOpenMac = "mac-studio"

    /// The Mac's tree with `ws-shell` (its terminal `terminal`) and the shown `ws-home`.
    static func shellOpenTree(_ terminal: ShellOpenTerminal) -> [Workspace] {
        let reply = Data("""
        {"ok":true,"data":{"workspace_revision":1,"workspaces":[
          {"id":4,"key":"ws-shell","name":"api","active":false,"screens":[{"id":3,"active":true,"active_pane":2,"panes":[
            {"id":2,"active_tab":0,"tabs":[\(terminal.json)]}]}]},
          {"id":5,"key":"ws-home","name":"cmux","active":true,"screens":[{"id":6,"active":true,"active_pane":7,"panes":[
            {"id":7,"active_tab":0,"tabs":[{"surface":9,"kind":"pty","title":"zsh","cwd":"/Users/me/src/cmux","dead":false}]}]}]}
        ]}}
        """.utf8)
        return (try? DaemonTree(reply: reply, macID: shellOpenMac).workspaces) ?? []
    }

    /// The Mac's tree arrives on the live link.
    func receiveShellTree(_ terminal: ShellOpenTerminal) {
        let rows = Self.shellOpenTree(terminal)
        shell.store.replaceWorkspaces(macID: Self.shellOpenMac, with: rows)
        shell.store.handleMacData(.received(count: rows.count), macID: Self.shellOpenMac)
        demoShellLog("tree \(terminal)")
    }

    func openShellWorkspace() {
        shell.store.requestOpen(tabID: "s1", in: "ws-shell")
        if let workspace = shell.store.workspace(id: "ws-shell") { shell.workspacesPath = [workspace] }
        demoShellLog("open ws-shell")
    }

    func shellOpen(_ name: String) async {
        if name == "agent-tab-closed" { return await agentTabClosed() }
        let store = shell.store
        store.tracksMacData = true
        store.macConnection[Self.shellOpenMac] = .connected
        shell.tab = .workspaces
        switch name {
        case "shell-open-cold":
            // Cold launch: last-known rows (an older build saved the parked tab as ended), the
            // link dialing; the workspace opens before the Mac answers.
            var cached = Self.shellOpenTree(.running)
            for index in cached.indices where cached[index].id == "ws-shell" {
                for tab in cached[index].tabs.indices { cached[index].tabs[tab].shellEnded = true }
            }
            store.replaceWorkspaces(macID: Self.shellOpenMac, with: cached)
            store.handleMacData(.restored(count: cached.count, savedAt: Date().addingTimeInterval(-3600)), macID: Self.shellOpenMac)
            store.handleMacData(.connecting, macID: Self.shellOpenMac)
            await pause(2.0)
            openShellWorkspace()
            await pause(1.5)
            receiveShellTree(.parked)
            await pause(0.8)
            receiveShellTree(.starting)
            await pause(0.5)
            receiveShellTree(.running)
        case "shell-open-slow":
            // Slow attach: the Mac lists the tab parked for seconds while its start waits.
            store.handleMacData(.connecting, macID: Self.shellOpenMac)
            receiveShellTree(.parked)
            await pause(2.0)
            openShellWorkspace()
            for _ in 0..<10 {
                await pause(0.5)
                receiveShellTree(.parked)
            }
            receiveShellTree(.starting)
            await pause(0.5)
            receiveShellTree(.running)
        case "shell-ended":
            // The real end: a running shell exits on the Mac while its page shows. Restart Shell
            // Here starts it again on the Mac, whose tree then lists it running.
            shell.mockCreation.onRestartShell = { [self] _, _ in receiveShellTree(.running) }
            store.handleMacData(.connecting, macID: Self.shellOpenMac)
            receiveShellTree(.running)
            await pause(2.0)
            openShellWorkspace()
            await pause(2.0)
            receiveShellTree(.ended)
        default:
            // Warm switch: the list is live; the opened workspace's terminal is parked, and the
            // page's attach starts it.
            store.handleMacData(.connecting, macID: Self.shellOpenMac)
            receiveShellTree(.parked)
            await pause(2.0)
            openShellWorkspace()
            await pause(0.4)
            receiveShellTree(.parked)
            await pause(0.4)
            receiveShellTree(.starting)
            await pause(0.4)
            receiveShellTree(.running)
        }
        demoShellLog("\(name) done")
    }

    /// `agent-tab-closed`: an agent chat is open when its tab closes on the Mac (the Mac stays
    /// connected). The chat goes back once the tab stays missing past the reconnect grace, as the
    /// Mac's closed tab goes; no "Tab closed" card.
    func agentTabClosed() async {
        AgentSessionDirectory.shared.makeSource = { summary in
            var summary = summary
            summary.status = .idle
            return MockAgentSession(summary: summary, richFirstTurn: false, history: true)
        }
        shell.tab = .chief
        shell.chiefPath.append(AgentChatDestination(workspaceID: "ws-cmux", tabID: "t-claude"))
        await pause(3.0)
        _ = shell.store.removeTab("t-claude", from: "ws-cmux")
        demoShellLog("t-claude closed on the Mac")
    }

    private func demoShellLog(_ line: String) {
        print("demo step: \(line)")
    }
}
#endif

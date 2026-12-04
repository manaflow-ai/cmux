#if os(iOS) && DEBUG
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import OSLog

private let probeLog = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// DEBUG-only (compiled out of Release): the pair-e2e rig's live new-tab leg
/// (`CMUX_MOBILE_NEWTAB_PROBE`). Opens the paired Mac's terminal workspace from the phone's
/// own live list once that Mac's link is up, as a tap in Workspaces does; the workspace's
/// tabs source then runs the picks (`WorkspaceTabsSource.runNewTabProbe`).
///
/// It follows the shell SwiftUI keeps (`attach`), not the one it started with: the root view
/// can be built again during launch, and a probe tied to the first view's task waited on a
/// shell that never got its link (run 20df51b2). Each change of what it waits on is logged,
/// so a run that never opens says why (teams, the active team's Macs, the workspace, the link).
@MainActor
enum NewTabLiveProbe {
    private static weak var shell: ShellModel?
    private static var started = false

    static func attach(_ shell: ShellModel) {
        self.shell = shell
        guard !started, ProcessInfo.processInfo.environment["CMUX_MOBILE_NEWTAB_PROBE"] != nil else { return }
        started = true
        Task { @MainActor in await openPairedMacWorkspace() }
    }

    private static func openPairedMacWorkspace() async {
        let focus = ProcessInfo.processInfo.environment["CMUX_MOBILE_FOCUS_MAC"]?.lowercased()
        var last = ""
        for _ in 0..<720 {
            if let shell {
                let store = shell.store
                let ws = store.workspaces.first { ws in
                    (focus == nil || ws.macID.lowercased() == focus) && ws.tabs.contains { $0.kind == .terminal }
                }
                let phase: MacDataMachine.Phase? = ws.map { store.macDataPhase($0.macID) }
                let macs: [String] = (store.activeTeam?.macs ?? []).map { "\($0.id.prefix(8)) \($0.name) online \($0.isOnline)" }
                let wsText: String = ws.map { String($0.id.prefix(8)) } ?? "none"
                let phaseText: String = phase.map { String(describing: $0) } ?? "-"
                var linkText = "none"
                var manage = "-"
                if let live = shell.live {
                    linkText = "\(live.link.target?.macID.prefix(8) ?? "none") \(live.link.phase)"
                    if let ws { manage = live.debugManageState(macID: ws.macID) }
                }
                var state = "teams \(store.teams.count), active \(store.activeTeamID.prefix(14)), macs \(macs), "
                state += "workspaces \(store.workspaces.count), the Mac's \(wsText), phase \(phaseText), "
                state += "link \(linkText); manage: \(manage)"
                if state != last {
                    probeLog.notice("newtab-probe shell: \(state, privacy: .public)")
                    last = state
                }
                if let ws, phase == .live, let tab = ws.tabs.first(where: { $0.kind == .terminal }) {
                    probeLog.notice("newtab-probe opening \(ws.id, privacy: .public) on \(tab.id, privacy: .public)")
                    store.requestOpen(tabID: tab.id, in: ws.id)
                    shell.tab = .workspaces
                    shell.workspacesPath = [ws]
                    // What the page's edit rights read, each change for 60 s after the open.
                    var seen = ""
                    for _ in 0..<240 {
                        let now = shell.live?.debugManageState(macID: ws.macID) ?? "no coordinator"
                        if now != seen { probeLog.notice("newtab-probe manage: \(now, privacy: .public)"); seen = now }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        probeLog.notice("newtab-probe shell: no connected workspace of the paired Mac in 180 s")
    }
}
#endif

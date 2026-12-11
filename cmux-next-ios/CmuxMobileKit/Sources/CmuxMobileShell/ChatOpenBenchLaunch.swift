// DEBUG and Demo builds only (compiled out of Release): opens and leaves the chats the open bench measures.
#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileWorkspaces
import Foundation

/// `CMUX_MOBILE_CHAT_OPEN_BENCH=N` (with `CMUX_MOBILE_STRESS_MOCK=M`): the open bench
/// (CmuxMobileAgentChat `ChatOpenBench`) opens the stress workspaces' agent chats in turn, as a
/// tap on a workspace's row opens one, and leaves each as Back does.
@MainActor
enum ChatOpenBenchLaunch {
    static func runIfRequested(_ shell: ShellModel) {
        guard ChatOpenBench.isRequested else { return }
        // `CMUX_MOBILE_CHAT_OPEN_BENCH_TAB=workspaces`: the launch rests on the Workspaces list, as a person's does before a row's tap.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_BENCH_TAB"] == "workspaces" { shell.tab = .workspaces }
        func chats() -> [(workspace: Workspace, tabID: String)] {
            shell.store.workspaces.filter { StressMockPlan.isSeeded($0.id) }.compactMap { workspace in
                workspace.tabs.first(where: \.isAgent).map { (workspace, $0.id) }
            }
        }
        Task { @MainActor in
            // The seeded chats open on the stress Mac once its hub is bound (`StressCodexLink`).
            for _ in 0..<400 {
                if StressCodexLink.isReady, !chats().isEmpty {
                    ChatOpenBench.run(open: { cycle in
                        let all = chats()
                        guard !all.isEmpty else { return nil }
                        let chat = all[cycle % all.count]
                        shell.store.requestOpen(tabID: chat.tabID, in: chat.workspace.id)
                        shell.tab = .workspaces
                        shell.workspacesPath = [chat.workspace]
                        return "\(cycle % all.count)/\(all.count)"
                    }, close: {
                        // As the Back button leaves (`WorkspaceScreen`'s `source.exit`).
                        if !WorkspaceLeave.popNow() { shell.workspacesPath = [] }
                    })
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            NSLog("%@", "CHATOPEN error no stress chat to open (CMUX_MOBILE_STRESS_MOCK unset?)")
        }
    }
}
#endif

// DEBUG and Demo builds only (compiled out of Release): opens the chat the scroll bench runs in.
#if DEBUG && os(iOS)
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// `CMUX_MOBILE_CHAT_BENCH=1` (with `CMUX_MOBILE_STRESS_MOCK=N`): the first stress workspace's
/// agent chat opens at launch with no tap, as a tap on its row opens it. The scroll bench
/// (CmuxMobileAgentChat `ChatScrollBench`) starts in it once its transcript has loaded.
@MainActor
enum ChatBenchLaunch {
    static func openIfRequested(_ shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["CMUX_MOBILE_CHAT_BENCH"] == "1" else { return }
        // `CMUX_MOBILE_CHAT_BENCH_LISTED=1`: the chat opens once the hub has the Mac's list of chats, as when a
        // person opens it from the Workspaces list (without it the bench opens it before the list is read).
        let waitsForList = environment["CMUX_MOBILE_CHAT_BENCH_LISTED"] == "1"
        Task { @MainActor in
            // The seeded chats open on the stress Mac once its hub is bound (`StressCodexLink`).
            for _ in 0..<200 {
                if StressCodexLink.isReady, !waitsForList || StressCodexLink.isListed, let workspace = shell.store.workspaces.first(where: { StressMockPlan.isSeeded($0.id) }),
                   let tab = workspace.tabs.first(where: \.isAgent) {
                    shell.store.requestOpen(tabID: tab.id, in: workspace.id)
                    shell.tab = .workspaces
                    shell.workspacesPath = [workspace]
                    NSLog("%@", "CHATBENCH opening \(workspace.id) \(tab.id)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            NSLog("%@", "CHATBENCH error no stress chat to open (CMUX_MOBILE_STRESS_MOCK unset?)")
        }
    }
}
#endif

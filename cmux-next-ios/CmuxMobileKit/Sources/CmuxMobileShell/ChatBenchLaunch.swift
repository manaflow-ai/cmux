// DEBUG and Demo builds only (compiled out of Release): opens the chat the scroll bench runs in.
#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import QuartzCore

/// `CMUX_MOBILE_CHAT_BENCH=1` (with `CMUX_MOBILE_STRESS_MOCK=N`): the first stress workspace's
/// agent chat opens at launch with no tap, as a tap on its row opens it. The scroll bench
/// (CmuxMobileAgentChat `ChatScrollBench`) starts in it once its transcript has loaded.
@MainActor
enum ChatBenchLaunch {
    private static var reopenObserver: NSObjectProtocol?

    static func openIfRequested(_ shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["CMUX_MOBILE_CHAT_BENCH"] == "1" else { return }
        // The bench's `open` pass: back to the Workspaces list, and a seeded chat opened again as a tap on
        // its row opens it (`chat` 0 is the bench's own; the others were never opened).
        reopenObserver = NotificationCenter.default.addObserver(forName: Notification.Name("cmux.chatbench.reopen"), object: nil,
                                                                queue: .main) { [weak shell] note in
            let leave = note.userInfo?["leave"] as? Bool ?? false
            let chat = note.userInfo?["chat"] as? Int ?? 0
            MainActor.assumeIsolated {
                guard let shell else { return }
                if leave {
                    shell.workspacesPath = []
                    return
                }
                let seeded = shell.store.workspaces.filter { StressMockPlan.isSeeded($0.id) }
                guard chat < seeded.count, let tab = seeded[chat].tabs.first(where: \.isAgent) else {
                    NSLog("%@", "CHATBENCH error no stress chat \(chat) to open")
                    return
                }
                shell.store.requestOpen(tabID: tab.id, in: seeded[chat].id)
                shell.workspacesPath = [seeded[chat]]
            }
        }
        Task { @MainActor in
            // The seeded chats open on the stress Mac once its hub is bound (`StressCodexLink`), after it wrote
            // every seeded history (a fixed-seed run of thousands of turns takes seconds): up to five minutes, or
            // `CMUX_MOBILE_CHAT_BENCH_LOAD_S` (a 100k-item transcript fixture's journal took over five on a loaded host).
            let waits = Int((environment["CMUX_MOBILE_CHAT_BENCH_LOAD_S"].flatMap(Double.init) ?? 300) * 20)
            for _ in 0..<max(waits, 6_000) {
                if StressCodexLink.isReady, let workspace = shell.store.workspaces.first(where: { StressMockPlan.isSeeded($0.id) }),
                   let tab = workspace.tabs.first(where: \.isAgent) {
                    ChatBenchClock.openAskedAt = CACurrentMediaTime()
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

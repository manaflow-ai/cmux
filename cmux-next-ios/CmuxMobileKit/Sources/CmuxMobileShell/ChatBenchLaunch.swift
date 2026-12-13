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
        // The scroll bench's `retitle` pass: the open workspace's tabs change as a Mac changes them.
        _ = NotificationCenter.default.addObserver(forName: Notification.Name("cmux.chat.bench.touch"), object: nil, queue: .main) { note in
            let kind = note.userInfo?["kind"] as? String ?? ""
            MainActor.assumeIsolated { touch(kind, shell) }
        }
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

    /// `tabs`: the open workspace gets a second agent tab (the strip of tabs a real workspace has). `title`:
    /// its last tab is retitled (a terminal's program, an agent naming its chat). `ownTitle`: the chat's
    /// own tab is. `status`: the last tab's agent starts or stops working.
    private static func touch(_ kind: String, _ shell: ShellModel) {
        let store = shell.store
        let openID = shell.workspacesPath.first?.id
        guard var row = store.workspaces.first(where: { $0.id == openID }), let chat = row.tabs.firstIndex(where: \.isAgent) else { return }
        func retitled(_ title: String) -> String { title.hasSuffix(" ·") ? String(title.dropLast(2)) : title + " ·" }
        let last = row.tabs.count - 1
        switch kind {
        case "tabs":
            guard row.tabs.count == 1 else { return }
            var second = WorkspaceTab(id: row.tabs[chat].id + "-b", kind: .agent, title: "second", harness: row.tabs[chat].harness)
            second.agentStatus = nil
            row.tabs.append(second)
        case "title": row.tabs[last].title = retitled(row.tabs[last].title)
        case "ownTitle": row.tabs[chat].title = retitled(row.tabs[chat].title)
        case "status": row.tabs[last].agentStatus = row.tabs[last].agentStatus == .working ? nil : .working
        default: return
        }
        store.updateWorkspaces(macID: row.macID, rows: [row])
    }
}
#endif

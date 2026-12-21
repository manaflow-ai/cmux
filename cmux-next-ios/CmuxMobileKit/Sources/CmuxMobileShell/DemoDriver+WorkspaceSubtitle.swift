#if os(iOS) && DEBUG
import CmuxMobileModel
import CmuxMobileWorkspaces
import Foundation

/// `-cmux-mobile-demo ws-subtitle-*`: the cmux workspace open on its first tab, the strip's middle chip
/// showing the tab's title and the workspace's name under it (`WorkspaceStripName`), for screenshots and
/// its UI test.
///
/// - `ws-subtitle-quiet`: the mock workspace as it is.
/// - `ws-subtitle-long`: a long workspace name, with 42 tabs.
/// - `ws-subtitle-one`: a single tab.
/// - `ws-subtitle-short-tab`: a `zsh` terminal first, so the chip is as narrow as it gets.
/// - `ws-subtitle-live`: opens as it is, then the workspace is renamed on the Mac 3 s later: the line
///   follows without a navigation.
extension DemoDriver {
    nonisolated static let workspaceSubtitleNames: Set<String> = [
        "ws-subtitle-quiet", "ws-subtitle-long", "ws-subtitle-one", "ws-subtitle-short-tab", "ws-subtitle-live",
    ]

    func workspaceSubtitle(_ name: String) async {
        let store = shell.store
        guard let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) else { return }
        switch name {
        case "ws-subtitle-long":
            store.workspaces[w].title = "cmux-next iOS workspace subtitle prototypes and review"
            var tabs = store.workspaces[w].tabs
            for i in tabs.count..<42 {
                tabs.append(WorkspaceTab(id: "t-sub-\(i)", kind: .terminal, title: "zsh \(i)"))
            }
            store.workspaces[w].tabs = tabs
        case "ws-subtitle-one":
            store.workspaces[w].tabs = Array(store.workspaces[w].tabs.prefix(1))
        case "ws-subtitle-short-tab":
            // A terminal: an agent tab's chip shows its session's title, not the tab's.
            store.workspaces[w].tabs.insert(WorkspaceTab(id: "t-sub-zsh", kind: .terminal, title: "zsh"), at: 0)
        default:
            break
        }
        store.requestOpen(tabID: store.workspaces[w].tabs.first?.id ?? "t-zsh", in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        guard name == "ws-subtitle-live" else { return }
        await pause(5.0)
        if let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) {
            store.workspaces[w].title = "cmux renamed"
        }
    }
}
#endif

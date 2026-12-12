#if os(iOS) && DEBUG
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation

/// `-cmux-mobile-demo ws-edge-*` (WorkspaceEdgeBackSwipeUITests): the cmux workspace on a tab of
/// each kind the `ws-*-idle` scenes do not open, as the app shows it, for the back swipe from the
/// leading edge (Aziz, 2026-12-04: "for all kinds of tabs that are opened in a workspace on iOS").
///
/// - `ws-edge-streamed`: Swift docs as the Mac's browser streamed (a synthetic Mac that renders a
///   page at the phone's size, `BrowserEventsDemoTransport` scene `resize`).
/// - `ws-edge-simulator`: a Mac phone tab's simulator, streamed from the same synthetic Mac.
/// - `ws-edge-screen-sharing`: the phone's Screen Sharing tab (launch with
///   `-devswitch.features.screenSharing on -cmux-mobile-screen-sharing-demo found`).
/// - `ws-edge-connecting`: the zsh tab still connecting to its Mac.
/// - `ws-edge-new-tab`: a terminal tab just made from New Terminal.
/// - `ws-edge-grid`: the workspace's tab overview.
///
/// A wide full-screen terminal app is `ws-terminal-idle` with `-CmuxMobileHostGridDemo 120x24,tui`.
extension DemoDriver {
    nonisolated static let edgeSwipeNames: Set<String> = [
        "ws-edge-streamed", "ws-edge-simulator", "ws-edge-screen-sharing", "ws-edge-connecting",
        "ws-edge-new-tab", "ws-edge-grid",
    ]

    /// The simulator tab `ws-edge-simulator` adds to the cmux workspace.
    static let edgeSimulatorTab = "t-edge-sim"

    func edgeSwipe(_ name: String) async {
        let store = shell.store
        var tab = "t-zsh"
        switch name {
        case "ws-edge-streamed", "ws-edge-simulator":
            let transport = BrowserEventsDemoTransport(scene: name == "ws-edge-streamed" ? "resize" : "video")
            StreamedBrowserDirectory.shared.opener = { transport }
            tab = "t-docs"
            if name == "ws-edge-simulator", let w = store.workspaces.firstIndex(where: { $0.id == "ws-cmux" }) {
                store.workspaces[w].tabs.append(WorkspaceTab(id: Self.edgeSimulatorTab, kind: .simulator, title: "iPhone 17",
                                                             subtitle: "Simulator"))
                tab = Self.edgeSimulatorTab
            }
        case "ws-edge-connecting":
            shell.terminalTabs.demoConnection = .connecting(mac: "Mac Studio")
        default:
            break
        }
        store.requestOpen(tabID: tab, in: "ws-cmux")
        shell.tab = .workspaces
        await pause(1.0)
        guard let workspace = store.workspace(id: "ws-cmux") else { return }
        shell.workspacesPath = [workspace]
        await pause(1.5)
        let director = WorkspaceDemoDirector.shared
        switch name {
        case "ws-edge-screen-sharing": director.post(.screenSharingTab)
        case "ws-edge-new-tab": director.post(.newTab("terminal"))
        case "ws-edge-grid": director.post(.showGrid(true))
        default: break
        }
    }
}
#endif

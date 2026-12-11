// DEBUG and Demo builds only: mock content is never compiled into Production.
// Darwin notifications (CFNotificationCenter) exist only on Apple platforms; the app alone starts it.
#if DEBUG && canImport(Darwin)
import Foundation

/// The mock Mac behind `ws-strip` (`CMUX_MOBILE_MOCK_STRIP=1`): a UI test changes its tabs as a
/// Mac's live list would, so the paged strip's live updates can be captured. The test posts a
/// Darwin notification `com.cmux.mock.strip.<action>`:
/// - `add`: a terminal opens at the end of the second pane (`t-strip-live-N`, "build N").
/// - `add-first`: the same at the end of the first pane (before the active tab of a later pane).
/// - `close`: the tab `add` or `add-first` opened last closes.
/// - `move`: the third pane's tabs reverse.
/// - `many`: eight more panes of five tabs each (a 49 tab workspace).
/// - `link-up`, `link-not-connected`, `link-reconnecting`, `link-offline`, `link-loading`,
///   `link-signed-out`: the mock Mac's link as (+) sees it (`MockWorkspaceCreationBackend.blocked`);
///   `CMUX_MOBILE_MOCK_LINK=<state>` sets it at launch.
@MainActor
public enum MockStripMac {
    public nonisolated static let prefix = "com.cmux.mock.strip."
    public nonisolated static let linkStates: [String: NewTabBlock] = [
        "not-connected": .notConnected, "reconnecting": .reconnecting, "offline": .offline,
        "loading": .loading, "signed-out": .signedOut,
    ]
    public nonisolated static let actions = ["add", "add-first", "close", "move", "many", "link-up"]
        + linkStates.keys.sorted().map { "link-" + $0 }
    private static weak var store: AppStore?
    private static weak var creation: MockWorkspaceCreationBackend?
    private static var opened: [String] = []
    private static var count = 0

    /// Listens for the test's notifications (once, with the mock strip on).
    public static func start(_ store: AppStore, creation: MockWorkspaceCreationBackend? = nil) {
        guard self.store == nil, ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_STRIP"] == "1" else { return }
        self.store = store
        self.creation = creation
        if let state = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_LINK"] { creation?.blocked = linkStates[state] }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for action in actions {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                guard let name = name?.rawValue as String? else { return }
                let action = String(name.dropFirst(MockStripMac.prefix.count))
                Task { @MainActor in MockStripMac.run(action) }
            }, (prefix + action) as CFString, nil, .deliverImmediately)
        }
    }

    /// Changes `ws-strip` as the Mac would, and publishes it as the Mac's list.
    public static func run(_ action: String) {
        if action.hasPrefix("link-") {
            creation?.blocked = linkStates[String(action.dropFirst("link-".count))]
            return
        }
        guard let store, var workspace = store.workspace(id: "ws-strip"), var layout = workspace.layout,
              !layout.screens.isEmpty else { return }
        var panes = layout.screens[0].panes
        switch action {
        case "add", "add-first":
            guard panes.count > 1 else { return }
            count += 1
            let id = "t-strip-live-\(count)"
            workspace.tabs.append(WorkspaceTab(id: id, kind: .terminal, title: "build \(count)", subtitle: workspace.directory))
            panes[action == "add" ? 1 : 0].tabIDs.append(id)
            opened.append(id)
        case "close":
            guard let id = opened.popLast() else { return }
            workspace.tabs.removeAll { $0.id == id }
            for i in panes.indices { panes[i].tabIDs.removeAll { $0 == id } }
        case "move":
            guard panes.count > 2 else { return }
            panes[2].tabIDs.reverse()
        case "many":
            let first = (panes.map(\.id).max() ?? 0) + 1
            for p in 0..<8 {
                let pane = first + p
                let ids = (1...5).map { "t-strip-p\(pane)-\($0)" }
                for (n, id) in ids.enumerated() {
                    workspace.tabs.append(WorkspaceTab(id: id, kind: .terminal, title: n == 0 ? "pane \(pane)" : "pane \(pane) · \(n + 1)",
                                                       subtitle: workspace.directory))
                }
                panes.append(WorkspaceLayout.Pane(id: pane, tabIDs: ids, activeTabID: ids[0]))
            }
        default:
            return
        }
        layout.screens[0].panes = panes
        workspace.layout = layout
        let macID = workspace.macID
        store.replaceWorkspaces(macID: macID, with: store.workspaces.filter { $0.macID == macID }.map {
            $0.id == workspace.id ? workspace : $0
        })
    }
}
#endif

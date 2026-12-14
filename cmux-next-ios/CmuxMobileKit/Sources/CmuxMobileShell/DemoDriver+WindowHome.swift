#if os(iOS) && DEBUG
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo workspaces-window-home`: the Mac's `list-workspaces` rows as a Mac with a
/// second window sends them, mapped by the app's own `DaemonTree` into the store. That window's own
/// Home (a workspace titled "Chief" whose pane holds Home's page first, the Mac's
/// `WorkspaceModel.isWindowHome`) sits pinned between other pinned workspaces, and a second window
/// Home is unpinned. The Mac's sidebar lists neither; the phone reaches them from its Chief tab.
extension DemoDriver {
    /// Launched by `-cmux-mobile-demo` (the UI tests) only, as `shellOpenNames`.
    nonisolated static let windowHomeNames: Set<String> = ["workspaces-window-home"]

    static let windowHomeMac = "mac-studio"

    /// The Mac's rows: pinned and unpinned workspaces, with a pinned and an unpinned window Home.
    static func windowHomeTree() -> [Workspace] {
        func pty(_ surface: Int, _ cwd: String) -> String {
            #"{"surface":\#(surface),"kind":"pty","title":"zsh","cwd":"\#(cwd)"}"#
        }
        let homePage = { (surface: Int) in
            #"{"surface":\#(surface),"kind":"conversation","title":"Chief","conversation":{"page":"home-dock"}}"#
        }
        func row(_ id: Int, _ name: String, pinned: Bool, _ tabs: [String]) -> String {
            #"{"id":\#(id),"key":"wh-\#(id)","name":"\#(name)","title":"\#(name)","resource_id":"ws_wh\#(id)","kind":"normal","pinned":\#(pinned),"screens":[{"id":\#(id),"active":true,"active_pane":\#(id),"panes":[{"id":\#(id),"active_tab":0,"tabs":[\#(tabs.joined(separator: ","))]}]}]}"#
        }
        let rows = [
            row(1, "stress-0605-debug-workspace-snapshot", pinned: true, [pty(101, "/Users/me/scratch/w0605")]),
            row(2, "stress-0941-refactor-notification-routing", pinned: true, [pty(201, "/Users/me/scratch/w0941")]),
            row(3, "Chief", pinned: true, [homePage(301), pty(302, "/Users/me")]),
            row(4, "stress-1061-speed-up-notification-routing", pinned: true, [pty(401, "/Users/me/scratch/w1061")]),
            row(5, "Performance", pinned: true, [pty(501, "/Users/me/src/perf")]),
            row(6, "workspace-1491", pinned: false, [pty(601, "/Users/me/src/a")]),
            row(7, "Chief", pinned: false, [homePage(701)]),
            row(8, "workspace-1490", pinned: false, [pty(801, "/Users/me/src/b")]),
        ]
        let reply = Data(#"{"ok":true,"data":{"workspace_revision":1,"registry_id":"reg-wh","workspaces":[\#(rows.joined(separator: ","))]}}"#.utf8)
        return (try? DaemonTree(reply: reply, macID: windowHomeMac).workspaces) ?? []
    }

    func windowHome(_ name: String) async {
        let store = shell.store
        store.tracksMacData = true
        store.macConnection[Self.windowHomeMac] = .connected
        let rows = Self.windowHomeTree()
        // Only the Mac's own rows: the mock's other workspaces of this Mac would hide where Chief sits.
        store.workspaces.removeAll { $0.macID == Self.windowHomeMac }
        store.replaceWorkspaces(macID: Self.windowHomeMac, with: rows)
        store.handleMacData(.received(count: rows.count), macID: Self.windowHomeMac)
        shell.tab = .workspaces
    }
}
#endif

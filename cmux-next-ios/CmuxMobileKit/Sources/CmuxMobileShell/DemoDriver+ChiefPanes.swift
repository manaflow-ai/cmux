#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// `-cmux-mobile-demo chief-panes`: the Chief tab with a Mac whose Home holds Chief's own panes and
/// tabs, the Mac's `list-workspaces` row mapped by the app's own `DaemonTree` (the chat dock column
/// on the left, Chief's splits to its right). `CMUX_MOBILE_MOCK_CHIEF_TABS=N` (default 6, 0 for
/// none) sets how many tabs Chief has open, spread over up to three panes. The Chief bar's zoom-out
/// button shows them; `-cmux-mobile-chief-tabs-open` presses it at launch.
extension DemoDriver {
    nonisolated static let chiefPanesNames: Set<String> = ["chief-panes"]

    /// What Chief opened on the Mac, in the order it opened them.
    private static let chiefTabs: [String] = [
        #"{"kind":"pty","title":"cargo test -p acpmux","cwd":"/Users/me/src/cmux/cmux-tui"}"#,
        #"{"kind":"browser","title":"cmux dev server","url":"http://localhost:5173/"}"#,
        #"{"kind":"pty","title":"tail -f daemon.log","cwd":"/Users/me/Library/Logs/cmux"}"#,
        #"{"kind":"browser","title":"PR #8213 · Chief panes on iPhone","url":"https://github.com/manaflow-ai/cmux/pull/8213"}"#,
        #"{"kind":"pty","title":"npm run dev","cwd":"/Users/me/src/web"}"#,
        #"{"kind":"browser","title":"tokio::sync - Rust","url":"https://docs.rs/tokio/latest/tokio/sync/"}"#,
        #"{"kind":"pty","title":"git log --oneline","cwd":"/Users/me/src/cmux"}"#,
        #"{"kind":"pty","title":"htop","cwd":"/Users/me"}"#,
        #"{"kind":"browser","title":"Sentry · Issues","url":"https://sentry.io/issues/"}"#,
        #"{"kind":"pty","title":"ssh build-mini-3","cwd":"/Users/me"}"#,
        #"{"kind":"browser","title":"Swift Forums","url":"https://forums.swift.org/"}"#,
        #"{"kind":"pty","title":"bun test webviews","cwd":"/Users/me/src/cmux/webviews"}"#,
    ]

    /// The Mac's Home row with `count` of Chief's tabs.
    static func chiefPanesTree(count: Int, macID: String) -> DaemonTree? {
        let paneCount = min(max(count, 0), 3)
        var paneTabs: [[String]] = Array(repeating: [], count: paneCount)
        for index in 0..<max(count, 0) {
            let template = chiefTabs[index % chiefTabs.count]
            let surface = 200 + index
            paneTabs[index % paneCount].append(#"{"surface":\#(surface),"# + template.dropFirst())
        }
        // Pane 1 is the chat dock (the Chief conversation, Home's page); 2, 3, 4 are Chief's.
        var panes = [#"{"id":1,"active_tab":0,"tabs":[{"surface":100,"kind":"conversation","title":"Chief","conversation":{"page":"home-dock"}}]}"#]
        for (offset, tabs) in paneTabs.enumerated() {
            panes.append(#"{"id":\#(offset + 2),"active_tab":0,"focused_at":\#(offset == 0 ? 9 : 1),"tabs":[\#(tabs.joined(separator: ","))]}"#)
        }
        let leaf = { (pane: Int) in #"{"type":"leaf","pane":\#(pane)}"# }
        let area: String? = switch paneCount {
        case 0: nil
        case 1: leaf(2)
        case 2: #"{"type":"split","split":11,"dir":"right","ratio":0.55,"a":\#(leaf(2)),"b":\#(leaf(3))}"#
        default: #"{"type":"split","split":11,"dir":"right","ratio":0.55,"a":\#(leaf(2)),"b":{"type":"split","split":12,"dir":"down","ratio":0.5,"a":\#(leaf(3)),"b":\#(leaf(4))}}"#
        }
        var columns = [#"{"width":0.35,"dock":{"edge":"left","role":"agent_chat"},"layout":\#(leaf(1))}"#]
        if let area { columns.append(#"{"width":0.65,"layout":\#(area)}"#) }
        let root = area.map { #"{"type":"split","split":10,"dir":"right","ratio":0.35,"a":\#(leaf(1)),"b":\#($0)}"# } ?? leaf(1)
        let screen = #"{"id":1,"active":true,"active_pane":\#(paneCount > 0 ? 2 : 1),"panes":[\#(panes.joined(separator: ","))],"layout":\#(root),"columns":[\#(columns.joined(separator: ","))]}"#
        let row = #"{"id":1,"key":"home-1","name":"Home","title":"Home","resource_id":"ws_home1","kind":"home","screens":[\#(screen)]}"#
        let reply = Data(#"{"ok":true,"data":{"workspace_revision":1,"registry_id":"reg-chief","workspaces":[\#(row)]}}"#.utf8)
        return try? DaemonTree(reply: reply, macID: macID)
    }

    func chiefPanes(_ name: String) async {
        let store = shell.store
        let macID = store.activeTeam?.macs.first?.id ?? "mac-studio"
        let count = ProcessInfo.processInfo.environment["CMUX_MOBILE_MOCK_CHIEF_TABS"].flatMap(Int.init) ?? 6
        if let tree = Self.chiefPanesTree(count: count, macID: macID) {
            store.setChiefHome(tree.homeWorkspaces.first, chatDock: tree.chatDockPanes, macID: macID)
        }
        shell.tab = .chief
    }
}
#endif

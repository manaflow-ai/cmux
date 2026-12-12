@testable import CmuxNextControl
import Foundation
import Testing

/// An agent's new tab in the column right of the Home chat opens right after its own tab there, not after the
/// person's selected tab or at the strip's end. Leo 2026-11-30: "you should be able to open up a tab not at the
/// rightmost part of the pane but immediately to the right of your own tab".
@Suite struct BrowserRightOwnTabPlaceTests {
    func column(with own: ControlTabInfo?) throws -> (BrowserRightColumn, ControlTopology) {
        var topology = BrowserPageRightTests.homeSnapshot().topology
        if let own {
            let workspace = try #require(topology.workspaces.firstIndex { $0.kind == "home" })
            let pane = try #require(topology.workspaces[workspace].screens[0].panes.firstIndex { $0.id == BrowserPageRightTests.rightPane })
            topology.workspaces[workspace].screens[0].panes[pane].tabs.insert(own, at: 1)
        }
        return (try #require(BrowserRightColumn.resolve(in: topology)), topology)
    }

    @Test func theNewTabFollowsTheAgentsOwnTab() throws {
        let own = ControlTabInfo(id: "tab_agent", surface: "40", kind: "browser", title: "Docs", url: "https://docs.example.com/")
        let (column, topology) = try column(with: own)
        guard case .beside(let anchor, let pane, _) = BrowserPageService.openPlace(column: column, topology: topology, own: "tab_agent") else {
            Issue.record("expected a tab beside the agent's own"); return
        }
        #expect(anchor == "tab_agent")
        #expect(pane == BrowserPageRightTests.rightPane)
    }

    @Test func withNoOwnTabThereTheSelectedTabAnchors() throws {
        let (column, topology) = try column(with: nil)
        // An own tab elsewhere (not in the column) does not pull the new tab out of the column.
        guard case .beside(let anchor, _, _) = BrowserPageService.openPlace(column: column, topology: topology, own: "tab_elsewhere") else {
            Issue.record("expected a tab beside the selected one"); return
        }
        #expect(anchor == "tab_user")
    }

    @Test func ownTabIsTheOpenedOneElseAHeldOne() async {
        let leases = BrowserTabLeases()
        _ = await leases.acquire("tab_held", for: "Muse")
        #expect(await leases.ownTab(of: "Muse", among: ["tab_user", "tab_held"]) == "tab_held")
        _ = await leases.acquire("tab_opened", for: "Muse", opened: true)
        #expect(await leases.ownTab(of: "Muse", among: ["tab_held", "tab_opened"]) == "tab_opened")
        #expect(await leases.ownTab(of: "Chief", among: ["tab_held", "tab_opened"]) == nil)
    }
}

import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// `cmux helper open --pane` into a pane of a workspace no window shows (one `workspace create` made in the
/// background). The App looked for the pane among the windows' mounted panes alone, so the open was refused with
/// `no pane`, after the person's Add on the card: each of 40 workspaces kept only its terminal (2026-12-16). Now the tab
/// opens in that pane, the window stays on its workspace, and a pane no workspace has is refused before anyone is asked.
/// The reply says `parked`, so a `focus` the caller asked for is not dropped unsaid.
///
/// The tab is counted in the daemon's pane, so the test rests on a daemon that holds page tabs
/// (`DaemonCapability.pageTabs`) and is connected, and says so before it counts: the same-tree daemon this suite
/// needs always does. The other path of the open, a daemon without page tabs, keeps the tab in the app alone
/// (``InternalPageTabStore/open(_:in:of:after:window:key:)``) and adds none to the daemon's pane; it is not run here,
/// since nothing turns that capability off for a live daemon without breaking its connection.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct RemoteLayerOpenInUnshownPaneTests {
    @Test func aHelperTabOpensInAPaneNoWindowShows() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let pages = try #require(services.pages.provider(.remoteLayer) as? RemoteLayerPageService)
            let window = try #require(services.windows.active)
            let shown = window.state.workspaceID
            let workspaceKey = WorkspaceKey.generate()
            _ = try await WorkspaceCreation.create(workspaceKey, name: "unshown", on: connection, repair: services.emptyWorkspaces) { workspace in
                try await WorkspaceCreation.firstTerminal(in: workspace, cwd: nil, on: connection)
            }
            let pane = try #require(await services.daemon.store.firstPane(mirroring: workspaceKey))
            #expect(services.paneController(for: pane) == nil, "no window shows the new workspace")
            let before = pane.tabs.count
            // The assumption the counts below rest on: this daemon holds page tabs, so the tab is a store tab of the pane.
            try #require(services.daemon.supports(DaemonCapability.pageTabs.rawValue), "the same-tree daemon holds page tabs; without them the tab is app-only and the pane's count does not move")
            guard case .connected = services.daemon.store.connectionState else {
                Issue.record("the daemon is connected, so the tab is a store tab: \(services.daemon.store.connectionState)")
                return
            }

            #expect(pages.target(["pane": pane.id], services: services) == nil, "the pane has a place for the tab")
            let reply = pages.open(["pane": pane.id, "empty": true, "focus": true], source: nil, services: services)
            let tab = try #require(reply["tab"] as? String, "the open was refused: \(reply)")
            #expect(reply["parked"] as? Bool == true, "a focus asked for a pane no window shows is said to be parked: \(reply)")
            try await PasswordManagerRouteTests.until({ pane.tabs.count == before + 1 }, report: { "the helper tab \(tab) is in the unshown pane; it holds \(pane.tabs.map(\.id)), \(before) before" })
            #expect(window.state.workspaceID == shown, "the window stayed on its workspace")

            // It is that store tab though no window shows it: `helper state` once said `-` here (and after a restart).
            // The pane lists a stand-in first, whose id is never told; the daemon's tab replaces it.
            let lasting = { pane.tabs.last?.snapshot.tabResourceID?.rawValue }
            try await PasswordManagerRouteTests.until({ lasting().map { !ProvisionalTab.isProvisional($0) } == true }, report: { "the daemon made the tab; the pane holds \(pane.tabs.map(\.id))" })
            let made = try #require(lasting())
            try await PasswordManagerRouteTests.until({ pages.panes.state(tab: tab)["store_tab"] as? String == made }, report: { "store_tab is \(pages.panes.state(tab: tab)["store_tab"] ?? "missing"), the pane's tab is \(made)" })
            #expect(pages.panes.state(tab: tab)["link"] as? String == "\(services.linkScheme)://tab/\(made)")

            // Named by its resource id, the same pane takes a second tab.
            if let resource = pane.resourceID?.rawValue {
                #expect(pages.target(["pane": resource], services: services) == nil)
                let second = pages.open(["pane": resource, "empty": true], source: nil, services: services)
                #expect(second["tab"] is String)
                #expect(second["parked"] as? Bool == true, "parked whether or not a focus was asked for")
                try await PasswordManagerRouteTests.until { pane.tabs.count == before + 2 }
            }

            let nowhere = pages.target(["pane": "no-such-pane"], services: services)
            #expect(nowhere?["code"] as? String == "not_found")
            #expect(pages.open(["pane": "no-such-pane", "empty": true], source: nil, services: services)["code"] as? String == "not_found")

            // A pane a window shows takes the tab where the person is: not parked.
            let here = pages.open(["empty": true], source: nil, services: services)
            #expect(here["tab"] is String, "the open was refused: \(here)")
            #expect(here["parked"] == nil, "a tab in a shown pane is not parked: \(here)")
        }
    }
}

import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// `cmux helper open --pane` into a pane of a workspace no window shows (one `workspace create` made in the
/// background). The App looked for the pane among the windows' mounted panes alone, so the open was refused with
/// `no pane`, after the person's Add on the card: each of 40 workspaces kept only its terminal (2026-12-16). Now the tab
/// opens in that pane, the window stays on its workspace, and a pane no workspace has is refused before anyone is asked.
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

            #expect(pages.target(["pane": pane.id], services: services) == nil, "the pane has a place for the tab")
            let reply = pages.open(["pane": pane.id, "empty": true], source: nil, services: services)
            let tab = try #require(reply["tab"] as? String, "the open was refused: \(reply)")
            try await PasswordManagerRouteTests.until({ pane.tabs.count == before + 1 }, report: { "the helper tab \(tab) is in the unshown pane; it holds \(pane.tabs.map(\.id)), \(before) before" })
            #expect(window.state.workspaceID == shown, "the window stayed on its workspace")

            // It is that store tab though no window shows it: `helper state` once said `-` here (and after a restart).
            let made = try #require(pane.tabs.last?.snapshot.tabResourceID?.rawValue)
            try await PasswordManagerRouteTests.until { pages.panes.state(tab: tab)["store_tab"] as? String == made }
            #expect(pages.panes.state(tab: tab)["link"] as? String == "\(services.linkScheme)://tab/\(made)")

            // Named by its resource id, the same pane takes a second tab.
            if let resource = pane.resourceID?.rawValue {
                #expect(pages.target(["pane": resource], services: services) == nil)
                #expect(pages.open(["pane": resource, "empty": true], source: nil, services: services)["tab"] is String)
                try await PasswordManagerRouteTests.until { pane.tabs.count == before + 2 }
            }

            let nowhere = pages.target(["pane": "no-such-pane"], services: services)
            #expect(nowhere?["code"] as? String == "not_found")
            #expect(pages.open(["pane": "no-such-pane", "empty": true], source: nil, services: services)["code"] as? String == "not_found")
        }
    }
}

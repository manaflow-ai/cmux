#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-17, on his iPhone: "when i open / collapse open recent the menu looks like it's being
/// cut in half momentarily with one half sliding up". The New Workspace menu (Open Recent ▸ the Mac's
/// folders) was rebuilt each time an agent's work moved a folder up the Mac's recent order, which
/// a Mac with agents at work does several times a second; a menu rebuilt while it is open re-lays
/// out under the finger. The toolbar now takes a new model only when more than the folders' order
/// changed (`WorkspacesToolbarReader`), so agents at work build the menu no more.
@MainActor
@Suite(.serialized) struct OpenRecentMenuStableTests {
    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @Test func agentsAtWorkDoNotRebuildTheMenu() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let controller = UIHostingController(rootView: NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { _ in })
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(1.0)
        let mac = try #require(store.workspace(id: "ws-web")?.macID)
        let before = creator.recentDirectories(on: mac)
        #expect(before.contains("~/Development/web") && before.contains("~/Development/ghostty"))
        #expect(NewWorkspaceMenuProbe.builds > 0, "the New Workspace menu was never built")

        let built = NewWorkspaceMenuProbe.builds
        let layers = NewWorkspaceMenuProbe.layers
        var orders: Set<[String]> = [before]
        // Twenty publishes of agents at work: the two folders swap places in the recent order each time.
        for tick in 1 ... 20 {
            var row = try #require(store.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty"))
            row.lastActivityAt = Date().addingTimeInterval(Double(tick))
            store.updateWorkspaces(macID: mac, rows: [row])
            settle(0.05)
            orders.insert(creator.recentDirectories(on: mac))
        }
        settle()
        #expect(orders.count > 1, "the recent order never moved")
        #expect(NewWorkspaceMenuProbe.builds == built,
                "the New Workspace menu was built \(NewWorkspaceMenuProbe.builds - built) more times over 20 publishes of agents at work; layer runs: \(NewWorkspaceMenuProbe.layers.map { "\($0.key) +\($0.value - layers[$0.key, default: 0])" }.sorted())")
    }
}
#endif

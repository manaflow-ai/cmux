#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-18: menus make him "chase" their options. The compose panel's Open Recent lists the
/// Mac's recent folders by activity, which agents at work reorder several times a second; the panel
/// read them live, so its folders swapped places under the finger while it was open. It now reads
/// them through a `MenuSnapshot` that holds still while the panel is open and takes the newest
/// order when it closes.
@MainActor
@Suite(.serialized) struct ComposeMenuStableTests {
    private func settle(_ seconds: TimeInterval = 0.4) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// One publish of agents at work: `ws-web` or `ws-ghostty` gets new activity, so the two
    /// folders swap places in the Mac's recent order.
    private func agentsWork(_ store: AppStore, mac: String, tick: Int) throws {
        var row = try #require(store.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty"))
        row.lastActivityAt = Date().addingTimeInterval(Double(tick))
        store.updateWorkspaces(macID: mac, rows: [row])
    }

    @Test func openRecentHoldsItsOrderWhileAgentsWork() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let controller = UIHostingController(rootView: NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { _ in })
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            WorkspaceComposeDemo.post(.close)
            window.isHidden = true
        }
        settle(1.0)
        let mac = try #require(store.workspace(id: "ws-web")?.macID)
        let before = creator.recentDirectories(on: mac)
        #expect(before.contains("~/Development/web") && before.contains("~/Development/ghostty"))

        WorkspaceComposeDemo.post(.open)
        settle(0.6)
        WorkspaceComposeDemo.post(.toggleRecent)
        settle(0.6)
        let shownAtOpen = try #require(WorkspaceComposeProbe.recentsShown.last, "Open Recent never laid out its folders")
        WorkspaceComposeProbe.recentsShown = []

        var orders: Set<[String]> = [before]
        for tick in 1 ... 20 {
            try agentsWork(store, mac: mac, tick: tick)
            settle(0.05)
            orders.insert(creator.recentDirectories(on: mac))
        }
        settle()
        #expect(orders.count > 1, "the recent order never moved")
        let moved = WorkspaceComposeProbe.recentsShown.filter { $0 != shownAtOpen }
        #expect(moved.isEmpty,
                "Open Recent re-laid out its folders in another order \(moved.count) times over 20 publishes of agents at work while it was open")

        // Closed, the panel takes the newest order: the next opening shows it.
        WorkspaceComposeDemo.post(.close)
        settle(0.6)
        let newest = creator.recentDirectories(on: mac)
        WorkspaceComposeDemo.post(.open)
        settle(0.6)
        WorkspaceComposeDemo.post(.toggleRecent)
        settle(0.6)
        #expect(WorkspaceComposeProbe.recentsShown.last == newest, "the panel kept a stale order after it closed")
    }
}
#endif

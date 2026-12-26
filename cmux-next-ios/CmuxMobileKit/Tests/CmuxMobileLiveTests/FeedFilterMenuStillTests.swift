#if os(iOS) && DEBUG
@testable import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit

/// Aziz, 2026-12-18: menus make him "chase" their options. The Feed's Filter menu sits in the bar
/// over a busy Mac: the screen that declares the bar read the Feed's items (SwiftUI re-hosts a bar's
/// items on each run of the view that declares them), and the menu's workspace toggles read the
/// workspaces, which every Mac publish rewrites (agents at work). Neither new events nor agents at
/// work build the menu or its toggles again now (`FeedListLayer`, `FeedFilterMenu`'s `MenuSnapshot`).
@MainActor
@Suite(.serialized) struct FeedFilterMenuStillTests {
    private func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @Test func eventsAndAgentsAtWorkDoNotRebuildTheFilterMenu() throws {
        let appStore = AppStore.mock()
        let screen = FeedScreen(path: .constant([])) {
            ToolbarItem(placement: .topBarLeading) { Button("Teams") {} }
        }
        .environment(appStore)
        let host = UIHostingController(rootView: screen)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(1.0)
        let menus = MenuBuildProbe.count("feed.filter"), toggles = MenuBuildProbe.count("feed.filter.workspaces")
        #expect(menus > 0, "the Filter menu was never built")
        #expect(toggles > 0, "the Filter menu's workspace toggles were never built")

        let mac = try #require(appStore.workspace(id: "ws-web")?.macID)
        for tick in 1 ... 20 {
            // A new event, and a publish of agents at work (a workspace's activity moves).
            FeedStore.shared.upsert(FeedStoreChurnTests.item("still-\(tick)", ago: -Double(tick)), atTop: true)
            var row = try #require(appStore.workspace(id: tick % 2 == 0 ? "ws-web" : "ws-ghostty"))
            row.lastActivityAt = Date().addingTimeInterval(Double(tick))
            appStore.updateWorkspaces(macID: mac, rows: [row])
            settle()
        }
        settle(0.4)
        // At most once: the first new event can settle a state the screen reads once (it was once
        // per event before, 20 of 20).
        #expect(MenuBuildProbe.count("feed.filter") <= menus + 1,
                "the Filter menu was built \(MenuBuildProbe.count("feed.filter") - menus) more times over 20 events and publishes")
        #expect(MenuBuildProbe.count("feed.filter.workspaces") == toggles,
                "the workspace toggles were built \(MenuBuildProbe.count("feed.filter.workspaces") - toggles) more times over 20 publishes of agents at work")
    }
}
#endif

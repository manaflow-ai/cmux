import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextUpdatedCard
import Testing

/// The native "Updated to Nightly" card's x sends `.dismissUpdated` through the sidebar's one
/// card-dismiss path, shows on hover, and accepts a first click even when another window is key.
@MainActor
@Suite(.serialized)
struct UpdatedCardDismissPathTests {
    @Test func theNativeIslandsDismissSendsTheSidebarsDismissIntent() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let model = SidebarModel(sections: [])
        var intents: [SidebarIntent] = []
        model.onIntent = { intents.append($0) }
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.updateSurfaces = UpdateSurfaceIslands(services: services)
        sidebar.updatedCardView.configure(SidebarUpdatedCard(title: "Updated", whatsNewTitle: "See What's New", dismissLabel: "Close"))
        let island = try #require(sidebar.updatedCardView.island as? UpdatedCardIsland, "the card mounts the native AppKit island")
        island.onDismiss?()
        #expect(intents == [.dismissUpdated], "the x goes through the sidebar's one card-dismiss path")
        sidebar.updatedCardView.configure(nil)
    }

    @Test func theNativeXShowsOnHoverTakesTheFirstClickAndDismisses() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let model = SidebarModel(sections: [])
        var intents: [SidebarIntent] = []
        model.onIntent = { intents.append($0) }
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.updateSurfaces = UpdateSurfaceIslands(services: services)
        let host = sidebar.updatedCardView
        host.configure(SidebarUpdatedCard(title: "Updated", whatsNewTitle: "See What's New", dismissLabel: "Close"))
        host.frame = NSRect(x: 0, y: 0, width: 200, height: 120)
        host.layoutSubtreeIfNeeded()

        #expect(!host.closeShown, "the x waits for the pointer")
        host.setHovered(true)
        #expect(host.closeShown, "the pointer on the card shows the x")
        #expect(host.closeButton.accessibilityLabel() == "Close")
        #expect(host.closeButton.frame.maxX == 200 - host.closeInset, "the x sits at the card's top right")
        #expect(host.subviews.last === host.closeButton, "the island never covers the x")
        #expect(!host.subviews.contains { $0 is CardSurfaceView }, "the host uses its one glass view")
        #expect(host.closeButton.acceptsFirstMouse(for: nil), "a first click in a window that is not key presses the x")

        host.closeButton.performClick(nil)
        #expect(intents == [.dismissUpdated], "the x goes through the sidebar's one card-dismiss path")

        host.configure(nil)
        #expect(!host.closeShown, "a card that comes back waits for the pointer again")
    }
}

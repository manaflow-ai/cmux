import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextHostedChief
import CmuxNextLayout
import Testing

extension ChiefPanelWindowTests {
    @Test func rightDockOpensBesideHomeWithoutMovingItsChief() async throws {
        try await WindowDockWindowTests.withDocks {
            var tree = Self.pageTree()
            tree.workspaces[3].screens = []
            let f = try await Fixture(keys: Self.keys, tree: tree)
            defer { f.close() }
            f.services.home.setCloudChiefs(HomeCloudChiefs(hosted: HomeChiefDefaultTests.hosted))
            f.services.home.localChiefRunning = false
            f.services.pages.register(HomeDockTab(services: f.services))
            f.services.windows.show(workspaceID: "k2", in: f.state, from: .thisWindow)
            f.frame()
            f.services.windows.show(workspaceID: "k0", in: f.state, from: .thisWindow)
            f.state.docks.dock("k3", at: .right, isSidebarPanel: true)
            f.controller.arrangeOnScreen()
            f.frame()
            let home = try #require(f.controller.content?.panes.values.first?.view.content)
            let messages = try #require(Self.descendants(home).compactMap { $0 as? TopHomePageView }.first)
            messages.show(HomeDockSelection(conversation: "conv_hosted"))
            let original = try #require(messages.host)
            let parent = try #require(original.superview)
            let page = try #require(f.controller.parked["k3"]?.dockEmptyView)
            let button = try #require(Self.descendants(page).compactMap { $0 as? NSButton }.first { $0.title == page.chiefTitle })
            try #require(!button.isHiddenOrHasHiddenAncestor && button.window != nil)
            button.performClick(nil)
            f.frame()
            let panel = try #require(f.controller.chiefPanelView)
            let dock = try #require(panel.chief as? HomeHostView)
            #expect(dock !== original && dock.control.conversation == original.control.conversation)
            #expect(original.superview === parent && !original.isHiddenOrHasHiddenAncestor)
            #expect(dock.window === original.window && !dock.isHiddenOrHasHiddenAncestor)
            #expect(f.controller.frameShownWorkspaceID == "k0")
            let close = try #require(Self.descendants(panel).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "window.chiefPanel.hide" })
            close.performClick(nil)
            f.frame()
            #expect(!f.controller.frameChiefPanelShown && !button.isHiddenOrHasHiddenAncestor)
            #expect(messages.host === original && original.superview === parent && !original.isHiddenOrHasHiddenAncestor)
            #expect(f.controller.frameShownWorkspaceID == "k0")
        }
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}

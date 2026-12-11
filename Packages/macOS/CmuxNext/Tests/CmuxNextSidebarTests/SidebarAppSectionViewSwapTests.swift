import AppKit
@testable import CmuxNextSidebar
import Testing

/// A pinned band shows the view its app section provider hands it now, not the first one it saw.
///
/// The provider makes a new mount (and view) when an app section's old mount ends: the customize app's
/// folder was moved away and back, or a section that failed to load is mounted again after a save. The
/// band kept the first view by section id, so the sidebar went on drawing the dead mount's error
/// ("init: main: Error: expecting ';' …", "no such app") over a script that loads.
@MainActor @Suite struct SidebarAppSectionViewSwapTests {
    private static let id = LayoutSectionID("sec_app_customize")
    private static let section = LayoutSection(id: id, region: .top, content: .app, contribution: "local/customize#cmux.section/1")

    private static func content(height: CGFloat = 24, collapsed: Set<LayoutSectionID> = []) -> SidebarRegionView.Content {
        SidebarRegionView.Content(sections: [section], infos: [:], collapsed: collapsed, look: SidebarSectionTunables.currentLook,
                                  metrics: .standard, drawsLines: false, appHeights: [id: height])
    }

    @Test func aNewViewFromTheProviderReplacesTheOldOne() throws {
        let region = SidebarRegionView(region: .top)
        let failed = NSView(), loaded = NSView()
        var current = failed
        region.appView = { _ in current }
        region.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        region.update(Self.content(), width: 240)
        #expect(failed.superview === region)

        // The section's mount was made again and its scene drew: the band lays out at the new height.
        current = loaded
        region.update(Self.content(height: 60), width: 240)

        #expect(loaded.superview === region, "the band still draws the dead mount's view")
        #expect(failed.superview == nil)
        #expect(region.appViews[Self.id] === loaded)
    }

    @Test func aNewViewAtTheSameHeightStillReplacesTheOldOne() throws {
        let region = SidebarRegionView(region: .top)
        let failed = NSView(), loaded = NSView()
        var current = failed
        region.appView = { _ in current }
        region.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        region.update(Self.content(), width: 240)

        // A one-row error and a one-row scene have the same height: the content is unchanged.
        current = loaded
        region.update(Self.content(), width: 240)

        #expect(loaded.superview === region, "the band still draws the dead mount's view")
        #expect(failed.superview == nil)
    }

    @Test func anInitiallyMissingProviderViewCanAppearAtTheSameHeight() {
        let region = SidebarRegionView(region: .top)
        let loaded = NSView()
        let content = Self.content()
        var current: NSView?
        var calls = 0
        region.appView = { _ in
            calls += 1
            return current
        }
        region.update(content, width: 240)
        #expect(region.appViews[Self.id] == nil)

        calls = 0
        region.update(content, width: 240)
        #expect(calls == 1, "nil to nil probes once without applying again")

        current = loaded
        region.update(content, width: 240)
        #expect(loaded.superview === region)
        #expect(region.appViews[Self.id] === loaded)
    }

    @Test func aRemovedProviderViewCanReturnAtTheSameHeight() {
        let region = SidebarRegionView(region: .top)
        let old = NSView(), replacement = NSView()
        let content = Self.content()
        var current: NSView? = old
        region.appView = { _ in current }
        region.update(content, width: 240)
        #expect(old.superview === region)

        current = nil
        region.update(content, width: 240)
        #expect(old.superview == nil)
        #expect(region.appViews[Self.id] == nil)

        current = replacement
        region.update(content, width: 240)
        #expect(replacement.superview === region)
        #expect(region.appViews[Self.id] === replacement)
    }

    @Test func anUnchangedCollapsedSectionDoesNotProbeItsProvider() {
        let region = SidebarRegionView(region: .top)
        let content = Self.content(collapsed: [Self.id])
        var calls = 0
        region.appView = { _ in calls += 1; return NSView() }
        region.update(content, width: 240)
        #expect(region.appViews[Self.id] == nil)
        calls = 0

        region.update(content, width: 240)
        #expect(calls == 0)
    }

}

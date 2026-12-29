import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows)
struct TabEdgeFadeCacheTests {
    @Test func cachesMaskGeometryAcrossUnchangedUpdatesAndInvalidatesOnResize() {
        let tabs = (0..<12).map { TabItem(id: TabID("tab-\($0)"), title: "Tab \($0)") }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: tabs[0].id))
        strip.dragsWindowFromEmptySpace = false
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        strip.frame = NSRect(x: 0, y: 0, width: 320, height: TabStripView.preferredHeight)
        window.contentView = strip
        strip.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()

        let fade = strip.edgeFade
        fade.update()
        let baseline = fade.geometryApplyCount
        #expect(baseline >= 1)
        #expect(fade.mask.locations?.count == 6)

        // Repeated updates with identical geometry hit the cache.
        fade.update()
        fade.update()
        #expect(fade.geometryApplyCount == baseline)

        // Clearing mask locations forces re-application.
        fade.mask.locations = nil
        fade.update()
        #expect(fade.geometryApplyCount == baseline + 1)
        #expect(fade.mask.locations?.count == 6)

        // Resizing the strip invalidates the geometry cache.
        strip.setFrameSize(NSSize(width: 460, height: TabStripView.preferredHeight))
        strip.layoutSubtreeIfNeeded()
        fade.update()
        #expect(fade.geometryApplyCount >= baseline + 2)
    }
}

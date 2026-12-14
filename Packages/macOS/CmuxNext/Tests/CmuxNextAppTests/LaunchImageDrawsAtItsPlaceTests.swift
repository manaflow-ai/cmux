import AppKit
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Aziz 2026-12-07: Cmd-T showed the tab before it under the New Tab page's address row. The kept New Tab picture is
/// the page under its native row, smaller than the pane's content area; drawn top-left over the area it covered the
/// row's band and left the bottom empty, so it was kept out (matched by the area's size, never found). A kept picture
/// now says where its pixels go (`AgentPagePicture.page`), and the pane draws it there, under the row it has now.
/// Runs a real pane in a window.
@MainActor @Suite(.serialized, .closesItsWindows) struct LaunchImageDrawsAtItsPlaceTests {
    private final class Rig {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let pane = PaneContentView(stripModel: TabStripModel(tabs: [TabItem(id: TabID("a"), title: "A")]), reveal: LaunchReveal(deadline: .zero))

        init() {
            window.isReleasedWhenClosed = false
            pane.frame = window.contentLayoutRect
            window.contentView = pane
            window.orderFrontRegardless()
            pane.layoutSubtreeIfNeeded()
        }

        /// The size of the pane's content area.
        var area: CGSize { pane.contentHost.bounds.size }

        /// Where the view that draws the picture's pixels lies in the content area: origin top-left, y down.
        var drawn: CGRect? {
            guard let cover = pane.launchImageView else { return nil }
            let view = cover.subviews.first ?? cover
            guard view.layer?.contents != nil else { return nil }
            let host = pane.contentHost, rect = view.convert(view.bounds, to: host)
            return CGRect(x: rect.minX, y: host.isFlipped ? rect.minY : host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }

        func tearDown() {
            pane.clearLaunchImage()
            window.orderOut(nil)
            window.close()
        }
    }

    private static func picture(_ size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
    }

    @Test func aPictureOfAPageUnderARowDrawsUnderTheRow() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let area = rig.area
        try #require(area.height > 100, "setup: the pane has no content area")
        let place = CGRect(x: 0, y: 40, width: area.width, height: area.height - 40)
        rig.pane.showLaunchImage(Self.picture(place.size), at: place)
        rig.pane.launchImageMayClear = { false }
        let cover = try #require(rig.pane.launchImageView)
        #expect(cover.frame == rig.pane.contentHost.bounds, "the cover is the whole content area, as every reader of it expects")
        #expect(cover.layer?.contents == nil, "the picture drew over the row's band too")
        #expect(rig.drawn == place, "the picture's pixels are not where the picture says: \(String(describing: rig.drawn))")
        #expect(cover.hitTest(CGPoint(x: 10, y: 10)) == nil, "the picture took a click meant for the pane")
    }

    /// The area changes by a point of pixel rounding while the picture shows (more drops the picture): it stays under the row.
    @Test func aPlacedPictureStaysUnderTheRowWhenTheAreaGrowsAPoint() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let area = rig.area
        let place = CGRect(x: 0, y: 40, width: area.width, height: area.height - 40)
        rig.pane.showLaunchImage(Self.picture(place.size), at: place)
        rig.pane.launchImageMayClear = { false }
        rig.pane.setFrameSize(NSSize(width: rig.pane.frame.width + 1, height: rig.pane.frame.height + 1))
        rig.pane.layoutSubtreeIfNeeded()
        try #require(rig.pane.launchImageView != nil, "setup: a point of rounding dropped the picture")
        #expect(rig.drawn == place, "the picture moved off its place: \(String(describing: rig.drawn))")
    }

    /// A picture of the whole area (a chat's last frame, every picture kept before this) draws as it did: the cover's own pixels.
    @Test func aPictureOfTheWholeAreaDrawsAsBefore() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let area = rig.area
        for place in [nil, CGRect(origin: .zero, size: area)] as [CGRect?] {
            rig.pane.showLaunchImage(Self.picture(area), at: place)
            rig.pane.launchImageMayClear = { false }
            let cover = try #require(rig.pane.launchImageView)
            #expect(cover.subviews.isEmpty)
            #expect(cover.layer?.contents != nil)
            #expect(cover.layer?.contentsGravity == .topLeft)
            #expect(rig.drawn == CGRect(origin: .zero, size: area))
        }
    }
}

import AppKit
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Aziz 2026-12-07: Cmd-T showed the tab before it under the New Tab page's address row. The kept New Tab picture was
/// never found: it is the page under its native row, and it was kept and asked for by the size of the pane's whole
/// content area. A kept picture says where its pixels go in the area (`AgentPagePicture.page`), and a page says where
/// its web contents lie (`AgentPaneView.pictureArea`), so the pane that draws it puts it under the row.
@MainActor @Suite(.serialized, .closesItsWindows) struct AgentPagePictureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func aPictureOfTheWholeAreaDrawsAcrossIt() {
        let picture = AgentPagePicture(filling: NSImage(size: NSSize(width: 800, height: 600)))
        #expect(picture.page == CGRect(x: 0, y: 0, width: 800, height: 600))
        #expect(picture.pane == CGSize(width: 800, height: 600))
    }

    private static func image(_ size: CGSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
    }

    /// A picture with a place draws in a view of its own inside the cover, under the row's band, and stays at the
    /// area's top-left when the area resizes; the cover's own layer draws nothing there.
    @Test func aPictureWithAPlaceDrawsInsideItsCoverAtThatPlace() throws {
        let cover = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        cover.wantsLayer = true
        let place = CGRect(x: 0, y: 40, width: 800, height: 560)
        AgentPagePicture.draw(Self.image(place.size), at: place, in: cover, scale: 2)
        let drawn = try #require(cover.subviews.first)
        #expect(cover.layer?.contents == nil, "the picture drew over the row's band too")
        #expect(drawn.layer?.contents != nil)
        #expect(drawn.layer?.contentsGravity == .topLeft)
        // The cover is not flipped: 40 pt under its top edge is its bottom 560 pt.
        #expect(drawn.frame == CGRect(x: 0, y: 0, width: 800, height: 560))
        cover.setFrameSize(NSSize(width: 820, height: 620))
        #expect(drawn.frame == CGRect(x: 0, y: 20, width: 800, height: 560), "the picture left the area's top-left")
    }

    /// Without a place, or with one at the area's origin, the cover's own layer draws the picture top-left, as before.
    @Test func aPictureAtTheAreasOriginDrawsInTheCoverItself() {
        for place in [nil, CGRect(x: 0, y: 0, width: 800, height: 560)] as [CGRect?] {
            let cover = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            cover.wantsLayer = true
            AgentPagePicture.draw(Self.image(CGSize(width: 800, height: 560)), at: place, in: cover, scale: 2)
            #expect(cover.subviews.isEmpty)
            #expect(cover.layer?.contents != nil)
            #expect(cover.layer?.contentsGravity == .topLeft)
        }
    }

    /// The rectangle a page's picture is kept with: the whole view without a row, the part under the row with one,
    /// from the top-left with y down, whichever way the view's own coordinates run.
    @Test func aPageUnderItsRowIsPicturedBelowTheRow() throws {
        let file = try #require(AgentPageTestRoot.page)
        let made = AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)), source: .bundled(file),
                                 pageHost: false, testRoot: true)
        let view = try #require(made)
        defer { view.close() }
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layoutSubtreeIfNeeded()
        #expect(view.pictureArea == CGRect(x: 0, y: 0, width: 800, height: 600), "no row: the page is the whole view")

        view.topBar.set(NSView()) { 40 }
        view.layoutSubtreeIfNeeded()
        #expect(view.pictureArea == CGRect(x: 0, y: 40, width: 800, height: 560), "the page lies under its 40 pt row")
        // Its size is the web contents' (what a snapshot of the page gives), not the page view's, a point taller in Chromium.
        #expect(view.pictureArea.size == view.topBar.contentFrame(in: view.bounds).size)
    }
}

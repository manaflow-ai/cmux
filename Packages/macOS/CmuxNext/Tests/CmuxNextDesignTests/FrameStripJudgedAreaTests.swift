import AppKit
import CmuxNextDesign
import Testing

/// The area a frame strip judges for a pane (``NSView/frameStripJudgedArea(budget:)``): a browser's page under its
/// toolbar, not the toolbar with it. With the toolbar in the rect, a blanked page (cmux#58266) never read as flat.
@MainActor
struct FrameStripJudgedAreaTests {
    final class Chrome: NSView, FrameStripContentArea {
        let page = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
        override init(frame: CGRect) {
            super.init(frame: frame)
            addSubview(NSView(frame: CGRect(x: 0, y: 160, width: 200, height: 40)))  // the toolbar
            addSubview(page)
        }
        required init?(coder: NSCoder) { nil }
        var frameStripContentArea: NSView { page }
    }

    @Test func aBrowserPaneIsJudgedOnItsPageArea() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let wrapper = NSView(frame: host.bounds)
        let chrome = Chrome(frame: host.bounds)
        host.addSubview(wrapper)
        wrapper.addSubview(chrome)
        #expect(host.frameStripJudgedArea() === chrome.page)
    }

    @Test func aPaneWithNoBrowserIsJudgedWhole() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        host.addSubview(NSView(frame: host.bounds))
        #expect(host.frameStripJudgedArea() === host)
    }

    @Test func aHiddenBrowserIsNotTheJudgedArea() {
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let chrome = Chrome(frame: host.bounds)
        chrome.isHidden = true
        host.addSubview(chrome)
        #expect(host.frameStripJudgedArea() === host)
    }
}

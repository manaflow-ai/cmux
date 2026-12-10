import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Helium-style omnibar zoom pill (`140%`): appears left of the trailing icons whenever page zoom != 100%,
/// hides at 100% and while editing, suppresses the duplicate outer `.zoom` toolbar button when hosted by
/// `BrowserChromeView`, and anchors the Zoom glass popover under the pill itself.
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarZoomButtonTests {
    private static func turnRunLoop() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {}
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    @Test func zoomPillShowsOnlyWhenZoomedAndHidesWhileEditing() {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        bar.frame = NSRect(x: 10, y: 20, width: 600, height: 34)
        window.contentView?.addSubview(bar)
        bar.update(url: URL(string: "https://example.com"), security: .none)

        bar.setZoom(1.0)
        #expect(bar.zoomButton.isHidden, "zoom pill is hidden at 100%")
        #expect(bar.zoomButton.shownText == "100%")

        bar.setZoom(1.4)
        #expect(!bar.zoomButton.isHidden, "zoom pill shows at 140%")
        #expect(bar.zoomButton.shownText == "140%")

        bar.debugType("exa")
        bar.layoutSubtreeIfNeeded()
        #expect(bar.zoomButton.isHidden, "zoom pill hides while editing the URL")

        window.makeFirstResponder(nil)
        bar.layoutSubtreeIfNeeded()
        #expect(!bar.zoomButton.isHidden, "zoom pill reappears after exiting edit mode")

        bar.setZoom(1.0)
        #expect(bar.zoomButton.isHidden, "zoom pill hides again when reset to 100%")
    }

    @Test func hidesZoomButtonSuppressesOuterToolbarMagnifierAndAnchorsPopoverToPill() async throws {
        let buttons = BrowserToolbarButtonsView()
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com"), zoom: 1.4))
        buttons.pinned = [.zoom]
        buttons.bind(tab)
        await ToolbarButtonsStateTests.settle()
        #expect(buttons.width(collapse: 0, button: 28, spacing: 3) == 59,
                "zoom + More both take toolbar width before hidesZoomButton is enabled")

        buttons.hidesZoomButton = true
        #expect(buttons.width(collapse: 0, button: 28, spacing: 3) == 28,
                "only More takes toolbar width when hidesZoomButton suppresses outer zoom")

        let pill = OmnibarZoomButton()
        pill.setZoom(1.4)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 60))
        host.addSubview(pill)
        host.addSubview(buttons)
        let window = ToolbarButtonsStateTests.window(host)
        defer { window.closeAfterTest() }

        buttons.zoomPopoverAnchor = pill
        #expect(buttons.anchor(for: .zoom) === pill,
                "Zoom popover anchors directly to the omnibar zoom pill")

        var capturedAnchor: NSView?
        buttons.showGlassMenu = { _, view in
            capturedAnchor = view
            return true
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "Zoom", action: nil, keyEquivalent: "")
        buttons.openGlass(menu, from: .zoom)
        #expect(capturedAnchor === pill)
        #expect(pill.isMenuOpen, "zoom pill stays highlighted while its popover is open")
        buttons.openGlassMenu?.close()
        Self.turnRunLoop()
        #expect(!pill.isMenuOpen)
    }
}

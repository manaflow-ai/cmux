import AppKit
@testable import CmuxNextApp
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Out of #80302's scope (Leo's ask names Back/Forward, their menus, chat links and the Bookmarks and History pages):
/// a middle click on the tab strip's + does as on base and opens no tab.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabStripPlusMiddleClickTests {
    @Test func aMiddleClickOnThePlusOpensNoTab() throws {
        let model = TabStripModel(tabs: [TabItem(id: TabID("sample"), title: "Chat")], selectedID: TabID("sample"))
        let strip = TabStripView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView = strip
        strip.frame = window.contentLayoutRect
        strip.layoutSubtreeIfNeeded()
        var intents: [TabStripIntent] = []
        model.intentHandler = { intents.append($0) }
        let plus = strip.newTabButton.convert(NSPoint(x: strip.newTabButton.bounds.midX, y: strip.newTabButton.bounds.midY), to: strip)
        #expect(strip.isInNewTabButton(plus))
        let base = strip.convert(plus, to: nil), height = window.contentView?.bounds.height ?? window.frame.height
        func middle(_ type: NSEvent.EventType) throws -> NSEvent {
            let event = try #require(DebugMouse.mouse(type, at: NSPoint(x: base.x, y: height - base.y), in: window, flags: [], clicks: 1))
            #expect(event.buttonNumber == 2)
            return event
        }
        strip.otherMouseDown(with: try middle(.otherMouseDown))
        strip.otherMouseUp(with: try middle(.otherMouseUp))
        #expect(intents.isEmpty, "a middle click on the + sent \(intents)")
    }
}

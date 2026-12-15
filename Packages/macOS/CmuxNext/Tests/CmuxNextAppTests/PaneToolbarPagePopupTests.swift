import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// A native top right button's page popup closes when another of the row's buttons is pressed, as a web menu closes on
/// a press outside it: the native press never reaches the page (2026-12-09, Session Info pressed under an open "..."
/// left both open on the swift-stack build; Leo: "make sure we get the best of both worlds aka current react popover
/// and then yeah the swift buttons").
@MainActor @Suite struct PaneToolbarPagePopupTests {
    private static let tools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")], popup: true),
        PaneTabRowTool(id: "needs-you", symbol: "bell", label: "Needs You",
                       menu: [PaneTabRowMenuItem(id: "row", label: "Row")], popup: true),
    ]

    private final class Page {
        var log: [String] = []
    }

    private func shown() -> (PaneToolbarView, Page, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        let view = PaneToolbarView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        window.contentView?.addSubview(view)
        let page = Page()
        view.onNativeToolPopup = { id, _ in page.log.append("open \(id)"); return true }
        view.onNativeToolPopupClose = { id in page.log.append("close \(id)") }
        view.onNativeTool = { id, _ in page.log.append("press \(id)") }
        view.show([], nativeItems: Self.tools)
        view.layoutSubtreeIfNeeded()
        return (view, page, window)
    }

    private func button(_ view: PaneToolbarView, _ id: String) -> TitlebarBandButton {
        view.nativeButtons[Self.tools.firstIndex { $0.id == id }!]
    }

    @Test func anotherButtonClosesTheOpenPopupFirst() {
        let (view, page, window) = shown()
        _ = window
        #expect(view.togglePagePopup(Self.tools[1], from: button(view, "chat-menu")))
        button(view, "inspector").performClick(nil)
        #expect(page.log == ["open chat-menu", "close chat-menu", "press inspector"])
        #expect(view.pagePopup == nil)
    }

    @Test func anotherPopupReplacesTheOpenOne() {
        let (view, page, window) = shown()
        _ = window
        #expect(view.togglePagePopup(Self.tools[1], from: button(view, "chat-menu")))
        #expect(view.togglePagePopup(Self.tools[2], from: button(view, "needs-you")))
        #expect(page.log == ["open chat-menu", "close chat-menu", "open needs-you"])
        #expect(view.pagePopup?.id == "needs-you")
    }

    @Test func theSameButtonStillToggles() {
        let (view, page, window) = shown()
        _ = window
        #expect(view.togglePagePopup(Self.tools[1], from: button(view, "chat-menu")))
        #expect(view.togglePagePopup(Self.tools[1], from: button(view, "chat-menu")))
        #expect(page.log == ["open chat-menu", "close chat-menu"])
        #expect(view.pagePopup == nil)
    }
}

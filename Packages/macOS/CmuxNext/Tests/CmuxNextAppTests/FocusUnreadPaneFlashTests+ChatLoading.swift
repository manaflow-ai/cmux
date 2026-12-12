import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextLayout
import Testing

/// https://github.com/manaflow-ai/cmux/issues/46908: a pane whose agent chat has not loaded yet
/// (its page is not up; in a test it never is) is focused while it rings. Its ring must blink
/// out on the screen at once, not only in the layout model, and not only once the focus leaves.
extension FocusUnreadPaneFlashTests {
    @Test func focusingAnAgentChatStillLoadingBlinksItsRingOutOnScreen() async throws {
        let fixture = try await Self.open(agentChat: true)
        defer {
            fixture.controller.teardown()
            fixture.window.close()
        }
        let pane = LayoutPaneID(fixture.unread.id)
        let host = try #require(Self.chatHost(of: pane, in: fixture.content.layoutView), "the chat pane has no host view")
        try await PinnedPageTests.until({ host.chromeInputs?.attention != nil }, report: { "the loading chat's pane never drew its ring" })
        fixture.content.layoutModel.focus(pane, source: .keyboard)
        try await PinnedPageTests.until({ fixture.controller.focus.state.pane == fixture.unread.id })
        try await PinnedPageTests.until({ fixture.content.layoutModel.attention[pane] == nil },
                                        report: { "focusing the loading chat left its ring in the model" })
        #expect(fixture.unread.tabs.first?.showsUnread == false, "focusing the loading chat left its blue dot")
        // What the person sees: the pane's own chrome, while the focus stays on it.
        try await PinnedPageTests.until({ host.chromeInputs?.attention == nil },
                                        report: { "the loading chat's pane kept drawing its ring while focused (\(String(describing: fixture.controller.focus.state.resolved)))" })
        #expect(host.chromeInputs?.readByEntry == true, "the loading chat's ring went without the dismiss flash")
        #expect(fixture.controller.focus.state.pane == fixture.unread.id, "the focus left the chat pane")
    }

    /// Leo (ask-3617574643): "if i click on a pane that has an attnetion ring before the agednt chat loads, it doesn't
    /// blink the ring". A click on the body of a ringing chat still loading (its page is not up, so nothing in the pane
    /// takes the click as a first responder and the focus need not move) blinks the ring out on the pane's own chrome in
    /// the click's pass, and the ring stays out while the person stays in the pane.
    @Test func clickingAnAgentChatStillLoadingBlinksItsRingOutOnScreen() async throws {
        try await clickLoadingChat(pointerFocusFirst: false)
    }

    /// The same click where the pointer moved the focus into the pane first (AppKit dispatches the press before the
    /// App's mouse-down hook): the focus pass leaves the read to the click, and the click still blinks it out.
    @Test func clickingAnAgentChatStillLoadingAfterThePointerFocusedItBlinksItsRingOut() async throws {
        try await clickLoadingChat(pointerFocusFirst: true)
    }

    private func clickLoadingChat(pointerFocusFirst: Bool) async throws {
        let fixture = try await Self.open(agentChat: true)
        defer {
            fixture.controller.teardown()
            fixture.window.close()
        }
        let pane = LayoutPaneID(fixture.unread.id)
        let host = try #require(Self.chatHost(of: pane, in: fixture.content.layoutView), "the chat pane has no host view")
        try await PinnedPageTests.until({ host.chromeInputs?.attention != nil }, report: { "the loading chat's pane never drew its ring" })
        #expect(fixture.controller.focus.state.pane == fixture.quiet.id, "the fixture's focus started on the ringing chat")
        fixture.content.contentView.layoutSubtreeIfNeeded()
        let root = fixture.content.layoutView
        let frame = try #require(root.frame(of: pane), "the chat pane has no frame")
        let point = root.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        if pointerFocusFirst { fixture.content.layoutModel.focus(pane, notify: true, source: .pointer) }
        fixture.services.notifications.noteMouseDown(in: fixture.window, at: point, synthetic: true)
        fixture.services.notifications.noteMouseUp(in: fixture.window, at: point)
        #expect(fixture.content.layoutModel.attention[pane] == nil, "the click on the loading chat left its ring in the model")
        #expect(fixture.content.layoutModel.attentionReadByEntry.contains(pane), "the click on the loading chat did not blink its ring out")
        try await PinnedPageTests.until({ host.chromeInputs?.attention == nil },
                                        report: { "the loading chat's pane kept drawing its ring after the click" })
        #expect(host.chromeInputs?.readByEntry == true, "the loading chat's ring went without the dismiss flash")
        #expect(fixture.unread.tabs.first?.showsUnread == false, "the click on the loading chat left its blue dot")
    }

    private static func chatHost(of pane: LayoutPaneID, in view: NSView) -> PaneHostView? {
        if let host = view as? PaneHostView, host.pane == pane { return host }
        for child in view.subviews { if let found = chatHost(of: pane, in: child) { return found } }
        return nil
    }
}

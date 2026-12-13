import AppKit
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// https://github.com/manaflow-ai/cmux/issues/74662: every link in an agent chat opened nothing. The chat shows in
/// Chromium, drawn in the pane's own window (in-tree pages, the default), and its WebKit view is made only when
/// needed (https://github.com/manaflow-ai/cmux/pull/74366). The gesture monitor looked for the person's click in
/// that WebKit view, found none, recorded no gesture, and the link's open (``AgentPaneNavigation/openOutside``,
/// which spends the click) refused every link. https://github.com/manaflow-ai/cmux/pull/74249 judges the click in
/// the Chromium page's own view; these tests pin that.
///
/// The person's click on the Chromium page in the pane's window is their gesture, and the link it clicks opens;
/// a click another process posts, or no click at all, still opens nothing.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneInTreeLinkClickTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A view that takes the keyboard, standing in for Chromium's `RenderWidgetHostViewCocoa` in the page.
    private final class KeyTaker: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// A chat in Chromium, its page drawn in the pane's own window, with no WebKit view made.
    private func inTreeChat() async throws -> (AgentPaneView, NSWindow) {
        let file = try #require(AgentPageTestRoot.page)
        // In-tree hosting draws Chromium's pixels in the pane window's own layer tree (`CEFTab.pageDrawsInHostLayer`
        // is `inTree.isInTree`), so the person's click arrives in the pane's window. A fake page that reports
        // otherwise is a page in Chromium's child window, whose clicks `judgeChromium` takes.
        let hosting = FakeChromiumHosting()
        hosting.onMade = { $0.drawsInHostLayer = true }
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, testRoot: true, chromium: hosting))
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(5)
        while !view.debugShowsChromium, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(view.debugShowsChromium, "setup: the chat never showed in Chromium")
        let content = try #require(view.chromiumPage?.contentView)
        try #require(content.window === window, "setup: the Chromium page is not in the pane's window (in-tree)")
        try #require(view.page?.drawsInOwnWindow == false, "setup: the Chromium page draws in a child window, not in-tree")
        try #require(view.webKitViewIfLoaded == nil,
                     "setup: the chat made a WebKit view; the click below would not prove the Chromium page takes it")
        return (view, window)
    }

    @Test func thePersonsClickOnAChromiumChatOpensTheLinkItClicked() async throws {
        let (view, window) = try await inTreeChat()
        defer { view.close(); window.close() }
        var opened: [URL] = []
        view.openURL = { url, _ in opened.append(url) }
        let link = try #require(URL(string: "https://github.com/manaflow-ai/cmux/pull/37660"))
        let open = try #require(view.page?.onOpenExternal)

        // No click: the page cannot open a link by itself.
        open(link)
        #expect(opened.isEmpty, "a link opened with no click of the person's")

        // A click another process posted on the link is not the person's.
        let posted = try AgentPanePostedClickTests.click(in: window, source: Int64(getpid()) + 1)
        view.judge(posted, eventWindow: window)
        open(link)
        #expect(opened.isEmpty, "a posted click opened the link")

        // The person's click on the page (the HID system's events carry source pid 0).
        view.judge(try AgentPanePostedClickTests.click(in: window, source: 0), eventWindow: window)
        #expect(view.model.transport.gestures.isAvailable, "the person's click on the Chromium chat was not their gesture")
        open(link)
        #expect(opened == [link], "the link the person clicked did not open")

        // The click is spent: a second open from the page with no new click opens nothing.
        open(link)
        #expect(opened == [link], "one click opened two links")
    }

    /// Lawrence, 2026-12-04: Open in a link's hover card opened nothing either. The card asks the host
    /// (`browser.openIn`, browserId `cmux`) and the host spends the same gesture, so the card's Open needs the person's
    /// click on the Chromium page too.
    @Test func thePersonsClickOnTheCardsOpenOpensTheLinkInACmuxTab() async throws {
        let (view, window) = try await inTreeChat()
        defer { view.close(); window.close() }
        var opened: [URL] = []
        view.model.onOpenPreview = { url in
            opened.append(url)
            return true
        }
        let link = try #require(URL(string: "http://127.0.0.1:17320/pr-74357-40e5355b"))
        let open = AgentPaneReplyRequest.openIn(url: link, browserId: "cmux")

        #expect(await view.model.respond(to: open)["ok"] as? Bool == false, "the card opened a link with no click")
        #expect(opened.isEmpty)

        view.judge(try AgentPanePostedClickTests.click(in: window, source: 0), eventWindow: window)
        #expect(await view.model.respond(to: open)["ok"] as? Bool == true, "the person's click on Open did not open the link")
        #expect(opened == [link])
    }

    @Test func aKeyPressWhileTheChromiumChatHasTheKeyboardIsTheGesture() async throws {
        let (view, window) = try await inTreeChat()
        defer { view.close(); window.close() }
        let content = try #require(view.chromiumPage?.contentView)
        let keys = KeyTaker(frame: content.bounds)
        content.addSubview(keys)
        try #require(window.makeFirstResponder(keys), "setup: the page view did not take the keyboard")
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        view.judge(try #require(NSEvent(cgEvent: event)), eventWindow: window)
        #expect(view.model.transport.gestures.consume(), "Return in the Chromium chat was not the person's gesture")
    }
}

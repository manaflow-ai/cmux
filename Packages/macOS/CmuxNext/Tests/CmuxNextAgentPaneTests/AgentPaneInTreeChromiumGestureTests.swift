import AppKit
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// An in-tree Chromium page (the default since #72530) draws as a view inside the pane, in the pane's own window: no
/// child page window, and no WebKit view. The person's key or click there is their gesture, as it is on WebKit and in
/// Chromium's child window. Before #74249, `judge` only knew those two, so it recorded nothing on an in-tree page, and
/// a chat the composer started in its suggested folder (a recent project, not a host root) was refused right after
/// launch: "Couldn't start Claude Code: This folder is outside the folders this pane may use." (2026-12-04, NIGHTLY
/// 8e1a9c6).
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneInTreeChromiumGestureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A view in the page that takes the keyboard, as Chromium's in-tree render view does.
    private final class Focusable: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// A pane showing a fake Chromium page in its own window; `inTree` sets whether the page draws in the window's
    /// layer tree (in tree) or in Chromium's child window.
    private func pane(inTree: Bool) async throws -> (AgentPaneView, NSWindow) {
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        hosting.onMade = { $0.drawsInHostLayer = inTree }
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
        try #require(view.debugShowsChromium, "setup: the Chromium page never showed")
        try #require(view.webKitViewIfLoaded == nil, "setup: a WebKit view would let the old check pass")
        return (view, window)
    }

    private func returnKey(source: Int64) throws -> NSEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: source)
        return try #require(NSEvent(cgEvent: event))
    }

    /// Focuses a view inside the page's in-tree view, as Chromium's render view takes the keyboard.
    private func focusPage(of view: AgentPaneView, in window: NSWindow) throws {
        let content = try #require(view.chromiumPage?.contentView)
        try #require(content.window === window, "setup: the in-tree page's view is not in the pane's window")
        let focusable = Focusable(frame: content.bounds)
        content.addSubview(focusable)
        try #require(window.makeFirstResponder(focusable), "setup: the page view did not take the keyboard")
    }

    @Test func thePersonsKeyOnAnInTreeChromiumPageIsTheirGesture() async throws {
        let (view, window) = try await pane(inTree: true)
        defer { view.close(); window.close() }
        try focusPage(of: view, in: window)
        let gestures = view.model.transport.gestures

        view.judge(try returnKey(source: Int64(getpid()) + 1), eventWindow: window)
        #expect(!gestures.isAvailable, "a key another process posted on the in-tree page counted as the person's")

        view.judge(try returnKey(source: 0), eventWindow: window)
        #expect(gestures.consume(), "the person's Return on an in-tree Chromium page recorded no gesture: a start in "
            + "the composer's suggested folder is refused as outside the pane's folders")
    }

    @Test func thePersonsClickOnAnInTreeChromiumPageIsTheirGesture() async throws {
        let (view, window) = try await pane(inTree: true)
        defer { view.close(); window.close() }
        let content = try #require(view.chromiumPage?.contentView)
        let click = try AgentPanePostedClickTests.click(in: window, source: 0)
        try #require(content.window === window && content.bounds.contains(content.convert(click.locationInWindow, from: nil)),
                     "setup: the click misses the in-tree page (\(click.locationInWindow)); the check would prove nothing")

        view.judge(try AgentPanePostedClickTests.click(in: window, source: Int64(getpid()) + 1), eventWindow: window)
        #expect(!view.model.transport.gestures.isAvailable, "a posted click on the in-tree page counted as the person's")

        view.judge(click, eventWindow: window)
        #expect(view.model.transport.gestures.consume(), "the person's click on an in-tree Chromium page recorded no gesture")
    }

    /// A page that draws in Chromium's child window takes its input there (``judgeChromium``): its placeholder view in
    /// the pane's window is no page the person types into, so a key in the pane's window with it focused is no gesture.
    @Test func aChildWindowPagesPlaceholderInThePanesWindowTakesNoGesture() async throws {
        let (view, window) = try await pane(inTree: false)
        defer { view.close(); window.close() }
        try focusPage(of: view, in: window)
        view.judge(try returnKey(source: 0), eventWindow: window)
        #expect(!view.model.transport.gestures.isAvailable)
    }
}

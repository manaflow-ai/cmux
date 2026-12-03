import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// A grant made before Chromium put the page's window over its view. It is a part of ``CEFDeferredFocusTests`` (the same
/// serialized suite and the same stand-in shim) in its own file.
extension CEFDeferredFocusTests {
    /// First-load focus, away arms (cmux12s, 2026-12-01): a page shown again in its pane was granted before Chromium
    /// put its window back over its view. The grant gave the page Chromium's focus, found no page window to give the
    /// keys ("granted: no page window", key=owner), and nothing granted again once the window came in: the cmux window
    /// kept the keys with no responder, and every key typed for the page reached no view. Each red row of every arm had
    /// that grant; each green row's grant found the window. The ask is kept until a page window of its cmux window comes
    /// in (its occlusion change, as AppKit reports a window ordered in), then granted once.
    @Test func anAskGrantedBeforeThePageWindowCameInGivesItTheKeysWhenItComesIn() throws {
        let (runtime, root) = try FocusSpyShim.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let (tab, _) = try createdTab(runtime, browser: 64)
        let window = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        try #require(window.contentView).addSubview(tab.contentView)
        Self.endTurn() // shown before the ask's turn (a page shown in it takes focus after its commit)
        let keys = KeyRecorder(key: window)
        tab.keyWindows = keys.seam

        tab.setFocused(true) // no page window over the view yet
        #expect(keys.made.isEmpty, "a grant with no page window moved the keys")
        // Review at 8c93a4c3: the wait is not a kept ask. A kept ask makes the page not ready for keys
        // (``BrowserTab/pageReady``), and a page window that never matched the view's rect held every key to its bound.
        #expect(!tab.pendingFocus, "the wait for the page window keeps the page's ask, so the page is not ready for keys")

        let page = pageWindow(over: tab, in: window) // Chromium orders the page window in
        defer { page.closeAfterTest() }
        runtime.windowGuard.onOcclusionChanged?(page)
        Self.endTurn()
        #expect(keys.key === page, "the page window came in, and the cmux window kept the keys of the page granted before it")
        #expect(keys.made.count == 1, "one ask made \(keys.made.count) key changes")
        #expect(!tab.pendingFocus, "the ask was granted and is still kept")

        runtime.windowGuard.onOcclusionChanged?(page) // a later flip of the same window
        Self.endTurn()
        #expect(keys.made.count == 1, "the ask was granted more than once")
    }

    /// The same ask, taken back before the page window came in (the person moved the focus on): the window coming in
    /// gives the page nothing.
    @Test func anAskTakenBackBeforeThePageWindowCameInIsNotGrantedWhenItComesIn() throws {
        let (runtime, root) = try FocusSpyShim.runtime()
        defer { try? FileManager.default.removeItem(at: root) }
        let (tab, _) = try createdTab(runtime, browser: 65)
        let window = ShownWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        try #require(window.contentView).addSubview(tab.contentView)
        Self.endTurn()
        let keys = KeyRecorder(key: window)
        tab.keyWindows = keys.seam

        tab.setFocused(true)
        tab.setFocused(false)
        FocusSpyShim.granted = []
        let page = pageWindow(over: tab, in: window)
        defer { page.closeAfterTest() }
        runtime.windowGuard.onOcclusionChanged?(page)
        Self.endTurn()
        #expect(FocusSpyShim.granted.isEmpty, "an ask taken back was granted when the page window came in")
        #expect(keys.made.isEmpty, "an ask taken back moved the keys when the page window came in")
    }
}

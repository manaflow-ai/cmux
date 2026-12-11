import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// 2026-12-04: typing in the omnibar flashed the whole suggestion card on every key. With in-tree pages the overlay host
/// puts the card on the window itself, not in its child panel, and the card's "still open" check asked only for the
/// panel (`content.window?.parent === window`). Each keystroke dismissed the card and presented it again from clear,
/// fading in over `MotionFade.omniboxPopup`. The card must stay presented and refill its rows in place on both
/// backends.
@MainActor
@Suite(.serialized, .closesItsWindows, .inTreePagesHeld)
struct OmnibarCardStaysWhileTypingTests {
    private func bar() -> (AddressBarView, NSWindow) {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        bar.frame = NSRect(x: 10, y: 240, width: 600, height: 34)
        window.contentView!.addSubview(bar)
        bar.update(url: URL(string: "https://example.com/"), security: .secure)
        window.orderFrontRegardless()
        return (bar, window)
    }

    /// Twenty keystrokes, each with new matches: one presented card the whole time, never dismissed and shown again.
    @Test(arguments: [true, false])
    func typingKeepsOneCardOnScreen(inTree: Bool) throws {
        InTreePages.shared.setForTesting(requested: inTree, engine: inTree ? .supported : .unknown)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let (bar, window) = bar()
        defer {
            let panel = WindowOverlayHost.existingHost(for: window)?.panel
            window.close()
            panel?.close()
        }
        let panel = bar.panel
        let url = try #require(URL(string: "https://example.com/"))
        var first: OverlayHandle?
        for keystroke in 1...20 {
            let typed = String(repeating: "a", count: keystroke)
            let rows = (0..<4).map { BrowserSuggestion(kind: .history, title: "\(typed) \($0)", detail: "", url: url, score: 1) }
            panel.show(rows, highlighted: 0, at: bar, pane: window.contentView!, in: window)
            let overlay = try #require(panel.overlay, "no card after \(keystroke) keys")
            if let first {
                #expect(overlay === first, "key \(keystroke) dismissed the card and presented it again (in-tree: \(inTree))")
            } else {
                first = overlay
            }
            #expect(overlay.isShown(over: window))
        }
        let host = try #require(WindowOverlayHost.existingHost(for: window))
        #expect(host.isRootInWindow == inTree, "SETUP: the card is not on the backend under test")
        if inTree { #expect(panel.cardView.window === window, "in-tree, the card is on the window itself") }
        panel.dismiss()
        #expect(first?.isShown(over: window) == false, "a dismissed card still reads as shown")
    }
}

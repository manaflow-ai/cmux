import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// An in-tree grant (`CEFInTreeHosting.grantFocus(browser:_:)`) counts only a keyboard that landed in the page's view.
/// A move AppKit answers true for while the window stays its own first responder (a move inside `didAddSubview`, from an
/// attach's retry) was counted as a grant: the caller dropped its ask, and the popup's grant after its move found none
/// (`CEFInTreePopupFocusTests` red on feat-cmux-next at 556ec501, after #74249 and #74610 merged).
@MainActor
@Suite(.serialized, .closesItsWindows, .inTreePagesHeld) struct CEFInTreeGrantLandsTests {
    typealias KeyView = CEFInTreeFirstLoadFocusTests.KeyView

    /// A window whose first-responder moves answer true and change nothing.
    final class MoveIgnoringWindow: NSWindow {
        override func makeFirstResponder(_ responder: NSResponder?) -> Bool { true }
    }

    /// The fork's side of one page: its WebContentsViewCocoa in cmux's container, with the main-frame view inside it.
    final class StandInPage {
        let contents = KeyView()
        let widget = KeyView()
        init() { contents.addSubview(widget) }
        var calls: CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] _, container in
                guard let container else { contents.removeFromSuperview(); return nil }
                contents.frame = container.bounds
                container.addSubview(contents)
                return contents
            }, contentView: { [self] _ in widget })
        }
    }

    /// A page in tree in `window`, its attach run.
    private func pageInTree(in window: NSWindow) throws -> (CEFInTreeHosting, StandInPage) {
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        try #require(window.contentView).addSubview(host)
        let hosting = CEFInTreeHosting(schedule: { $0() })
        hosting.view = host
        let page = StandInPage()
        try #require(hosting.pageWindowCreated(browser: 9, calls: page.calls))
        try #require(hosting.isInTree && page.widget.window === window, "the page did not go in tree: the test proves nothing")
        return (hosting, page)
    }

    private static let frame = NSRect(x: 0, y: 0, width: 400, height: 300)

    @Test func aMoveThatAnswersTrueButLeavesTheKeyboardIsNoGrant() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let window = MoveIgnoringWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let (hosting, page) = try pageInTree(in: window)
        var focused = 0

        let granted = hosting.grantFocus(browser: 9) { focused += 1 }

        #expect(focused == 1, "Chromium's focus call did not run")
        #expect(window.firstResponder !== page.widget)
        #expect(!granted, "a move that left the window its own first responder counted as a grant: the caller drops its ask")
    }

    @Test func aMoveThatLandsIsAGrant() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let window = NSWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let (hosting, page) = try pageInTree(in: window)

        #expect(hosting.grantFocus(browser: 9) {})
        #expect(window.firstResponder === page.widget)
    }

    @Test func aKeyboardInsideThePageViewIsAGrantAndStaysWhereItIs() throws {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        let window = NSWindow(contentRect: Self.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let (hosting, page) = try pageInTree(in: window)
        let inner = KeyView()
        page.widget.addSubview(inner)
        try #require(window.makeFirstResponder(inner))

        #expect(hosting.grantFocus(browser: 9) {})
        #expect(window.firstResponder === inner, "the grant took the keyboard from a view inside the page")
    }
}

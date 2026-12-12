import AppKit
@testable import CmuxNextBrowser
import Testing

/// Lawrence 2026-12-06: "hold shift click should just open in split to right". A click mapped to
/// `splitRight` asks the host for the split right of the page, whatever `layout.linkPlacement` says,
/// in both engines; a script's request (no user gesture) keeps Chrome's new window.
struct ShiftClickSplitRightTests {
    private func splitRight() throws -> BrowserLinkAction {
        try #require(BrowserLinkAction(rawValue: "splitRight"), "there is no split-right link action")
    }

    private func isSplitRight(_ disposition: BrowserNewTabDisposition?) -> Bool {
        disposition.map { String(describing: $0) } == "splitRight"
    }

    @Test func chromiumShiftClickAsksForTheSplitOnTheRight() throws {
        let mapping = BrowserLinkClickMapping(shiftClick: try splitRight())
        let placement = CEFLinkClicks.placement(for: .newWindow, userGesture: true, click: nil, now: 0, mapping: mapping)
        guard case .tab(let disposition) = placement else { Issue.record("no tab: \(placement)"); return }
        #expect(isSplitRight(disposition))
    }

    @Test func aScriptsNewWindowKeepsChromesDefault() throws {
        let mapping = BrowserLinkClickMapping(shiftClick: try splitRight())
        #expect(CEFLinkClicks.placement(for: .newWindow, userGesture: false, click: nil, now: 0, mapping: mapping) == .tab(.newWindow))
    }

    @Test func webKitShiftClickAsksForTheSplitOnTheRight() throws {
        let click = WebKitLinkClick(flags: .shift, button: 0, mapping: BrowserLinkClickMapping(shiftClick: try splitRight()))
        guard case .open(let disposition) = click else { Issue.record("no new tab: \(click)"); return }
        #expect(isSplitRight(disposition))
    }
}

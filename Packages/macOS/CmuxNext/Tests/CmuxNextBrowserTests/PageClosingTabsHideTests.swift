@testable import CmuxNextBrowser
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Cmd-W on a pane's last Chromium tab kept the tab, and so the pane, on screen while the page ran its beforeunload:
/// the page area emptied first, the address row and the tab stayed, and the pane collapsed 20 refreshes after the key
/// (film of 2026-12-07). One tab closed alone whose page cannot ask (``PageClosingTabs/canAsk``) now leaves its strip in
/// the key's turn (``PageClosingTabs/hide(_:lift:restore:)``) while its page closes out of sight. This set says when that
/// hide ends: lifted as the page's own close closes the tab, and rolled back when the page asks after all, comes forward,
/// goes away without closing, or says nothing for the limit.
@MainActor
struct PageClosingTabsHideTests {
    private final class Rig {
        let clock = ManualClock()
        var rows: [String] = []
        var lifted = 0, restored = 0
        let page = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        lazy var closing: PageClosingTabs = {
            let closing = PageClosingTabs(journal: { [unowned self] id, event in rows.append("\(id) \(event)") })
            closing.clock = clock
            return closing
        }()

        /// The person closes tab `id`: its page begins deciding and the tab leaves its strip.
        func close(_ id: String = "t1") {
            closing.begin(id, page: page)
            closing.hide(id, lift: { [unowned self] in lifted += 1 }, restore: { [unowned self] in restored += 1 })
        }

        /// Lets an observation's or a timer's hop to the main actor run.
        func turn() async { for _ in 0..<50 { await Task.yield() } }
    }

    /// Only a page that says it cannot ask is hidden: one that does not say (WebKit, a stand-in) can, so its tab waits.
    @Test func aPageThatDoesNotSayCanAsk() {
        let rig = Rig()
        #expect(rig.closing.canAsk(rig.page))
    }

    @Test func aHiddenTabIsLiftedByItsPagesOwnClose() {
        let rig = Rig()
        rig.close()
        #expect(rig.closing.hides("t1"))
        #expect(rig.closing.hidesAny)
        rig.closing.heard(.close, from: "t1")
        #expect(rig.lifted == 1, "the page's close did not lift its tab's hide before the tab is looked up")
        #expect(rig.restored == 0)
        #expect(!rig.closing.hides("t1"))
        #expect(!rig.closing.hidesAny)
        #expect(!rig.closing.contains("t1"), "the decision is over")
        #expect(rig.rows.first == "t1 page-close hidden")
        #expect(rig.rows.last?.hasPrefix("t1 page-close lifted ms=") == true, "journalled \(rig.rows)")
        // The tab's close that follows ends the decision again: nothing more to lift.
        rig.closing.end("t1")
        #expect(rig.lifted == 1)
    }

    @Test func aCloseOfTheTabByAnotherPathLiftsItsHide() {
        let rig = Rig()
        rig.close()
        rig.closing.end("t1")
        #expect(rig.lifted == 1)
        #expect(rig.restored == 0)
        #expect(!rig.closing.hides("t1"))
    }

    @Test func aPageThatComesForwardHasItsTabBackFirst() {
        let rig = Rig()
        rig.close()
        rig.closing.heard(.activate, from: "t1")
        #expect(rig.restored == 1, "a page that comes forward to ask found its tab still out of its strip")
        #expect(rig.lifted == 0)
        #expect(!rig.closing.hides("t1"))
        #expect(rig.rows.last?.hasPrefix("t1 page-close restored by=activate ms=") == true, "journalled \(rig.rows)")
        // The page's later close (the person chose Leave) closes a tab that is in its strip: nothing to lift.
        rig.closing.heard(.close, from: "t1")
        #expect(rig.lifted == 0)
        #expect(rig.restored == 1)
    }

    @Test func aPageThatAsksBringsItsTabBack() async throws {
        let rig = Rig()
        rig.close()
        await rig.turn()
        #expect(rig.restored == 0)
        rig.page.enqueuePrompt(.beforeUnload(isReload: false), origin: "https://example.com") { _ in }
        for _ in 0..<200 where rig.restored == 0 { await rig.turn() }
        #expect(rig.restored == 1, "a page asked \"Leave site?\" while its tab was out of its strip")
        #expect(rig.lifted == 0)
        #expect(rig.rows.last?.hasPrefix("t1 page-close restored by=ask ms=") == true, "journalled \(rig.rows)")
    }

    @Test func aPageThatSaysNothingForTheLimitHasItsTabBack() async throws {
        let rig = Rig()
        rig.close()
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: PageClosingTabs.limit - .milliseconds(1))
        await rig.turn()
        #expect(rig.restored == 0)
        #expect(rig.closing.hides("t1"))
        rig.clock.advance(by: .milliseconds(1))
        await rig.turn()
        #expect(rig.restored == 1, "a page that never decided kept its tab out of its strip past the limit")
        #expect(rig.lifted == 0)
        #expect(!rig.closing.hides("t1"))
        #expect(rig.rows.last?.hasPrefix("t1 page-close restored by=limit ms=") == true, "journalled \(rig.rows)")
    }

    @Test func aLiftedHideIsNotRolledBackAtTheLimit() async throws {
        let rig = Rig()
        rig.close()
        try await rig.clock.waitForSleeper()
        rig.closing.heard(.close, from: "t1")
        rig.clock.advance(by: PageClosingTabs.limit + .seconds(1))
        await rig.turn()
        #expect(rig.lifted == 1)
        #expect(rig.restored == 0, "a closed tab came back at the limit")
    }

    @Test func otherRequestsOfThePageLeaveTheHideAlone() {
        let rig = Rig()
        rig.close()
        rig.closing.heard(.notice("x"), from: "t1")
        rig.closing.heard(.activate, from: "t2")
        rig.closing.heard(.close, from: "t2")
        #expect(rig.closing.hides("t1"))
        #expect(rig.lifted == 0)
        #expect(rig.restored == 0)
    }

    @Test func eachTabsHideEndsOnItsOwn() {
        let rig = Rig()
        var events: [String] = []
        rig.closing.begin("a", page: rig.page)
        rig.closing.hide("a", lift: { events.append("lift a") }, restore: { events.append("restore a") })
        rig.closing.begin("b", page: rig.page)
        rig.closing.hide("b", lift: { events.append("lift b") }, restore: { events.append("restore b") })
        rig.closing.heard(.close, from: "b")
        #expect(events == ["lift b"])
        #expect(rig.closing.hides("a"))
        rig.closing.heard(.activate, from: "a")
        #expect(events == ["lift b", "restore a"])
        #expect(!rig.closing.hidesAny)
    }
}

import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Closing a blank tab whose list of recent pages was open, onto another blank tab of its pane, took the list off the
/// screen and showed a new one a few frames later, on every close (films of 2026-12-08: the list is missing for three
/// to four frames after each close of a burst). A pane's browser tabs share one bar and one card, so the card now stays
/// where it is until the next tab's rows replace the old ones in place (`OmnibarKeptCard`,
/// `BrowserChromeView.endOmnibarEditing(closingOnto:)`). The counts below: cards presented across such a close (1, the
/// same one), keeps begun (1), and keeps that ended with no rows (0); and for every switch that is not such a close,
/// keeps begun (0) with the card gone in the same turn, as before.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct OmnibarCardKeptOverCloseTests {
    @MainActor private final class Rig {
        let clock = ManualClock()
        let window: NSWindow
        let chrome: BrowserChromeView
        /// Two blank tabs and one that shows a page, all of one pane's chrome.
        let a: BrowserEntry, b: BrowserEntry, page: BrowserEntry
        var bar: AddressBarView { chrome.addressBar }

        init() {
            a = BrowserEntry(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: nil)))
            b = BrowserEntry(tab: MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: nil)))
            let url = URL(string: "https://page.example/")!
            let loaded = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: url))
            loaded.load(url)
            page = BrowserEntry(tab: loaded)
            chrome = BrowserChromeView(tab: a.tab)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            chrome.frame = window.contentLayoutRect
            window.contentView = chrome
            chrome.bind(a.tab, state: a.state)
            chrome.layoutSubtreeIfNeeded()
            window.orderFrontRegardless()
            chrome.addressBar.keptCard.clock = clock
            // Only the rows a test sends arrive: the engine's own (none, a moment later) would close the card under it.
            chrome.addressBar.controller.suggest = { _ in OmniboxDelivery.finished }
        }

        func rows(_ name: String, _ count: Int) -> [BrowserSuggestion] {
            (0..<count).map { BrowserSuggestion(kind: .history, title: "\(name) \($0)", detail: "", url: URL(string: "https://\(name)\($0).example/")!, score: 1) }
        }

        /// The bar takes the keyboard as Cmd-L or a new tab gives it, and asks for its rows.
        func focusBar() { bar.controller.send(.focusGained(.keyboard)) }

        /// The rows the bar asked for arrive.
        func deliver(_ name: String, _ count: Int) {
            bar.controller.send(.suggestions(generation: bar.state.generation, rows: rows(name, count)))
        }

        /// The shown tab's bar has the keyboard, nothing typed, and its recent pages under it.
        func openCard() throws -> OverlayHandle {
            focusBar()
            deliver("a", 3)
            #expect(bar.state.isPopupOpen && bar.state.isZeroPrefix, "SETUP: the bar shows no card of recent pages")
            return try #require(bar.panel.overlay, "SETUP: no card on screen")
        }

        /// The pane shows `next` after the tab that left: the chrome binds it, as `PaneController.showSelected` does next.
        func show(_ next: BrowserEntry) {
            chrome.bind(next.tab, state: next.state)
            chrome.layoutSubtreeIfNeeded()
        }

        /// Lets a timer's hop to the main actor run, for 2 s at the longest.
        func until(_ done: () -> Bool) async throws {
            for _ in 0..<2_000 where !done() { try await Task.sleep(for: .milliseconds(1)) }
        }

        func tearDown() {
            let panel = WindowOverlayHost.existingHost(for: window)?.panel
            window.close()
            panel?.close()
            a.close()
            b.close()
            page.close()
        }
    }

    /// The bug's case. One card the whole way: kept over the close with no row highlighted, still there when the next
    /// tab's bar has the keyboard, and the same card holds the next tab's rows.
    @Test func aBlankTabClosedOntoABlankTabKeepsItsCardUntilTheNextRowsShow() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        let card = try rig.openCard()
        #expect(bar.debugCardTopShown)

        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b), "the close onto a blank tab kept no card")
        #expect(!bar.state.hasFocus, "the closed tab's edit did not end")
        #expect(bar.keptCard.isKept)
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window), "the card left the screen with the closed tab")
        #expect(bar.debugCardTopShown, "the bar lost its card top over a card that stays")
        #expect(bar.panel.rowViews.allSatisfy { !$0.isHighlighted }, "a kept row is highlighted")

        rig.show(rig.b)
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window), "binding the next tab took the card away")
        rig.focusBar()
        #expect(bar.keptCard.isKept, "the next tab's bar asked for its rows and the card was let go")
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window), "the card left before the next rows came")

        rig.deliver("b", 2)
        #expect(!bar.keptCard.isKept, "the next tab's rows are on the card and it still counts as kept")
        #expect(bar.state.isPopupOpen)
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window), "the next tab's rows came on a card presented again")
        #expect(bar.panel.rowViews.count == 2, "the card holds \(bar.panel.rowViews.count) rows, the next tab has 2")
        #expect(bar.debugCardTopShown)
        #expect(bar.keptCard.begun == 1 && bar.keptCard.dropped == 0, "keeps begun \(bar.keptCard.begun), dropped \(bar.keptCard.dropped)")
    }

    /// A burst: the next tab closes too before its rows came. The same card stays for the tab after it.
    @Test func aSecondCloseBeforeTheRowsCameKeepsTheSameCard() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        let card = try rig.openCard()
        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b))
        rig.show(rig.b)
        rig.focusBar()

        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.a), "the second close of the burst let the card go")
        rig.show(rig.a)
        rig.focusBar()
        #expect(bar.keptCard.isKept)
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window))
        rig.deliver("a", 3)
        #expect(bar.panel.overlay === card && card.isShown(over: rig.window))
        #expect(bar.keptCard.begun == 2 && bar.keptCard.dropped == 0, "keeps begun \(bar.keptCard.begun), dropped \(bar.keptCard.dropped)")
    }

    /// The next tab's rows never come (its bar never takes the keyboard): the card goes at the limit, not before.
    @Test func aKeptCardWhoseRowsNeverComeGoesAtTheLimit() async throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        _ = try rig.openCard()
        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b))
        rig.show(rig.b)
        try await rig.clock.waitForSleeper()
        rig.clock.advance(by: OmnibarKeptCard.limit - .milliseconds(1))
        for _ in 0..<50 { await Task.yield() }
        #expect(bar.keptCard.isKept && bar.panel.isVisible, "the card went before the limit")

        rig.clock.advance(by: .milliseconds(1))
        try await rig.until { !bar.keptCard.isKept }
        #expect(!bar.panel.isVisible, "the card of a closed tab stayed past the limit")
        #expect(!bar.debugCardTopShown, "the bar kept its card top with no card under it")
        #expect(bar.keptCard.dropped == 1)
    }

    /// The next tab's bar takes the keyboard back as a tab that was left from its bar does, which asks for no rows:
    /// nothing will replace the old rows, so the card goes in that turn.
    @Test func aNextBarThatAsksForNoRowsLetsTheCardGoAtOnce() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        _ = try rig.openCard()
        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b))
        rig.show(rig.b)
        bar.controller.send(.focusGained(.programmatic))
        #expect(!bar.keptCard.isKept && !bar.panel.isVisible, "a card no rows will replace stayed on screen")
        #expect(!bar.debugCardTopShown)
        #expect(bar.keptCard.dropped == 1)
    }

    /// The next tab's bar had the keyboard and lost it before its rows came: the card goes with it.
    @Test func aNextBarThatLosesTheKeyboardLetsTheCardGoAtOnce() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        _ = try rig.openCard()
        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b))
        rig.show(rig.b)
        rig.focusBar()
        #expect(bar.keptCard.isKept)
        bar.controller.send(.focusLost)
        #expect(!bar.keptCard.isKept && !bar.panel.isVisible, "the card stayed under a bar that lost the keyboard")
        #expect(bar.keptCard.dropped == 1)
    }

    /// Every switch that is not a blank tab closed onto a blank tab takes the card away in its own turn, as before:
    /// a plain switch, a close onto a tab that shows a page, and a close of a tab with typed text.
    @Test func anyOtherSwitchTakesTheCardAwayAtOnce() throws {
        for kind in ["switch", "page", "typed"] {
            let rig = Rig()
            defer { rig.tearDown() }
            let bar = rig.bar
            _ = try rig.openCard()
            if kind == "typed" {
                bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "sw", selection: NSRange(location: 2, length: 0)), .insert))
                #expect(bar.panel.isVisible, "SETUP: the typed text closed the card")
            }
            let kept = rig.chrome.endOmnibarEditing(closingOnto: kind == "switch" ? nil : kind == "page" ? rig.page : rig.b)
            #expect(!kept && !bar.keptCard.isKept, "\(kind): the card was kept")
            #expect(bar.panel.overlay == nil, "\(kind): the card stayed on screen")
            #expect(!bar.debugCardTopShown, "\(kind): the bar kept its card top")
            #expect(bar.keptCard.begun == 0, "\(kind): keeps begun \(bar.keptCard.begun)")
        }
    }

    /// A kept card and then a switch to a tab that shows a page: the card goes when that switch ends the edit.
    @Test func aSwitchAwayFromAKeptCardLetsItGo() throws {
        let rig = Rig()
        defer { rig.tearDown() }
        let bar = rig.bar
        _ = try rig.openCard()
        #expect(rig.chrome.endOmnibarEditing(closingOnto: rig.b))
        rig.show(rig.b)
        #expect(!rig.chrome.endOmnibarEditing(), "a plain switch kept the card")
        #expect(!bar.keptCard.isKept && bar.panel.overlay == nil, "the card stayed over a plain switch")
        rig.show(rig.page)
        #expect(!bar.debugCardTopShown)
        #expect(bar.keptCard.dropped == 1)
    }
}

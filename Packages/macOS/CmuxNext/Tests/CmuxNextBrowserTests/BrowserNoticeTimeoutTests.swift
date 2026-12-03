import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// The page notice ends on its own (manaflow-ai/cmux#73296: "Opened in WebKit: this site's protected media
/// does not play in Chromium." stayed until closed). An informational notice fades after five seconds, one
/// with an action button after ten; the pointer on it holds it, and a notice shown again or replaced, or a
/// hidden tab's notice shown when its tab shows, starts its full time over.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserNoticeTimeoutTests {
    /// Lets the timer's hop to the main actor run.
    private static func settle() async { for _ in 0..<50 { await Task.yield() } }

    /// Moves `clock` by `duration` once the notice's timer sleeps on it, then lets the timeout run.
    private static func advance(_ clock: ManualClock, by duration: Duration) async throws {
        try await clock.waitForSleeper()
        clock.advance(by: duration)
        await settle()
    }

    // MARK: The notice's own timer

    @Test func anInformationalNoticeTimesOutAfterFiveSeconds() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Opened in WebKit"
        notice.restartTimer()
        #expect(notice.shownDuration == .seconds(5))
        try await Self.advance(clock, by: .milliseconds(4_900))
        #expect(timeouts == 0, "not before its five seconds")
        clock.advance(by: .milliseconds(100))
        await Self.settle()
        #expect(timeouts == 1)
        #expect(!notice.isTimerRunning)
    }

    @Test func aNoticeWithAnActionShowsForTenSeconds() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Download blocked"
        notice.action = (title: "Site settings", run: {})
        notice.restartTimer()
        #expect(notice.shownDuration == .seconds(10))
        try await Self.advance(clock, by: .seconds(9))
        #expect(timeouts == 0, "an action notice gives the person time to reach its button")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(timeouts == 1)
    }

    @Test func thePointerOnTheNoticeHoldsItAndLeavingStartsItsFullTimeAgain() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Opened in WebKit"
        notice.restartTimer()
        try await Self.advance(clock, by: .seconds(4))
        notice.pointerChanged(true)
        #expect(notice.isHeld && !notice.isTimerRunning, "hover holds the notice")
        clock.advance(by: .seconds(60))
        await Self.settle()
        #expect(timeouts == 0, "a held notice never times out")
        notice.restartTimer()
        #expect(!notice.isTimerRunning, "shown again under the pointer, it still waits")
        notice.pointerChanged(false)
        #expect(notice.isTimerRunning)
        try await Self.advance(clock, by: .seconds(4))
        #expect(timeouts == 0, "leaving starts the full five seconds, not the one left")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(timeouts == 1)
    }

    @Test func aStoppedNoticeNeverTimesOut() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.restartTimer()
        try await clock.waitForSleeper()
        notice.stopTimer()
        clock.advance(by: .seconds(10))
        await Self.settle()
        #expect(timeouts == 0)
    }

    @Test func aParkedNoticeWaitsAndStartsItsFullTimeWhenBackOnScreen() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.restartTimer()
        try await Self.advance(clock, by: .seconds(4))
        notice.pageOverlayOnScreenChanged(false)
        notice.restartTimer()
        #expect(notice.isParked && !notice.isTimerRunning, "off screen, a new show still waits")
        clock.advance(by: .seconds(60))
        await Self.settle()
        #expect(timeouts == 0)
        notice.pageOverlayOnScreenChanged(true)
        try await Self.advance(clock, by: .seconds(4))
        #expect(timeouts == 0, "back on screen, it has its full five seconds")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(timeouts == 1)
    }

    // MARK: Through the chrome and the tab state

    private static func chrome(clock: ManualClock) -> (BrowserChromeView, NSWindow, MockBrowserTab) {
        let tab = BrowserChromeTabHooksTests.tab("a.example")
        let chrome = BrowserChromeView(tab: tab)
        chrome.pageOverlays.clock = clock
        return (chrome, BrowserChromeTabHooksTests.shown(chrome), tab)
    }

    @Test func theChromesNoticeFadesOnItsOwn() async throws {
        let clock = ManualClock()
        let (chrome, window, tab) = Self.chrome(clock: clock)
        defer {
            window.close()
            BrowserPageRetirement(tab: tab, chrome: chrome).retire()
        }
        chrome.showNotice("Opened in WebKit: this site's protected media does not play in Chromium.")
        #expect(chrome.noticeText != nil)
        try await Self.advance(clock, by: .seconds(5))
        #expect(chrome.noticeText == nil, "the notice went after five seconds")
    }

    @Test func aReplacedNoticeStartsItsTimeOver() async throws {
        let clock = ManualClock()
        let (chrome, window, tab) = Self.chrome(clock: clock)
        defer {
            window.close()
            BrowserPageRetirement(tab: tab, chrome: chrome).retire()
        }
        chrome.showNotice("first")
        try await Self.advance(clock, by: .seconds(3))
        chrome.showNotice("second")
        try await Self.advance(clock, by: .seconds(3))
        #expect(chrome.noticeText == "second", "the replacement got its own five seconds")
        clock.advance(by: .seconds(2))
        await Self.settle()
        #expect(chrome.noticeText == nil)
    }

    @Test func aHiddenTabsNoticeGetsItsTimeWhenItsTabShows() async throws {
        let clock = ManualClock()
        let (chrome, window, a) = Self.chrome(clock: clock)
        let b = BrowserChromeTabHooksTests.tab("b.example")
        defer {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()
        chrome.bind(a, state: stateA)
        stateB.showNotice("for b")
        clock.advance(by: .seconds(30))
        await Self.settle()
        chrome.bind(b, state: stateB)
        #expect(chrome.noticeText == "for b", "time does not run for a notice nobody saw")
        try await Self.advance(clock, by: .seconds(5))
        #expect(chrome.noticeText == nil, "shown, it fades after its five seconds")
        #expect(stateB.noticeText == nil)
    }

    /// A tab that waits for Chromium keeps its notice past its five seconds (#73193): it fades on screen as any notice
    /// does, but the tab shown again, or a pane rebuilt for it after its workspace hibernated, says why again.
    @Test func aNoticeItsTabKeepsUntilResolvedFadesButComesBackWithItsTab() async throws {
        let clock = ManualClock()
        let (chrome, window, a) = Self.chrome(clock: clock)
        let b = BrowserChromeTabHooksTests.tab("b.example")
        defer {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()
        chrome.bind(a, state: stateA)
        stateA.showNotice("waits for Chromium", untilResolved: true)
        try await Self.advance(clock, by: .seconds(5))
        #expect(chrome.noticeText == nil, "on screen, it fades after its five seconds")
        #expect(stateA.noticeText == "waits for Chromium", "its tab keeps it: the page still waits")
        chrome.bind(b, state: stateB)
        chrome.bind(a, state: stateA)
        #expect(chrome.noticeText == "waits for Chromium", "the tab shown again says why again")
        stateA.hideNotice(saying: "waits for Chromium")
        #expect(stateA.noticeText == nil, "its condition ended: it goes")
    }

    @Test func aNoticeParkedWithItsTabRestartsWhenTheTabReturns() async throws {
        let clock = ManualClock()
        let (chrome, window, a) = Self.chrome(clock: clock)
        let b = BrowserChromeTabHooksTests.tab("b.example")
        defer {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()
        chrome.bind(a, state: stateA)
        stateA.showNotice("for a")
        try await Self.advance(clock, by: .seconds(4))
        chrome.bind(b, state: stateB)
        clock.advance(by: .seconds(30))
        await Self.settle()
        #expect(stateA.noticeText == "for a", "a parked notice keeps waiting for its tab")
        chrome.bind(a, state: stateA)
        try await Self.advance(clock, by: .seconds(4))
        #expect(chrome.noticeText == "for a", "back on screen, it has its full time again")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(chrome.noticeText == nil)
    }

    @Test func aNoticeOnAHiddenPageWaitsUntilThePageShowsAgain() async throws {
        let clock = ManualClock()
        let (chrome, window, tab) = Self.chrome(clock: clock)
        defer {
            window.close()
            BrowserPageRetirement(tab: tab, chrome: chrome).retire()
        }
        chrome.showNotice("Opened in WebKit")
        try await Self.advance(clock, by: .seconds(3))
        // The pane hid without a tab switch (PageFloatingOverlays parks the card).
        chrome.isHidden = true
        chrome.syncPageOverlays()
        clock.advance(by: .seconds(30))
        await Self.settle()
        #expect(chrome.noticeText == "Opened in WebKit", "no time runs while nobody can see it")
        chrome.isHidden = false
        chrome.syncPageOverlays()
        try await Self.advance(clock, by: .seconds(4))
        #expect(chrome.noticeText == "Opened in WebKit", "shown again, it gets its full five seconds")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(chrome.noticeText == nil)
    }
}

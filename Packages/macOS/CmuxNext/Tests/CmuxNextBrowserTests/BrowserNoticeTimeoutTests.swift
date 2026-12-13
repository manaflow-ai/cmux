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

    @Test func leavingTheNoticeStartsItsFullTimeAgain() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Opened in WebKit"
        notice.restartTimer()
        try await Self.advance(clock, by: .seconds(3))
        notice.pointerChanged(true)
        #expect(notice.isHeld)
        notice.pointerChanged(false)
        try await Self.advance(clock, by: .seconds(4))
        #expect(timeouts == 0, "leaving starts the full five seconds, not the two left")
        clock.advance(by: .seconds(1))
        await Self.settle()
        #expect(timeouts == 1)
    }

    /// A hold whose exit never came (the pointer left during a drag, which sends no exit) ends with the notice's
    /// time: when it is up, the pointer is found again, and it is not on the notice.
    @Test func aHoldWhoseExitNeverCameEndsWithTheNoticesTime() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Opened in WebKit"
        notice.restartTimer()
        try await clock.waitForSleeper()
        notice.pointerChanged(true)
        #expect(notice.isHeld && notice.isTimerRunning, "the time keeps running under a hold")
        try await Self.advance(clock, by: .seconds(5))
        #expect(timeouts == 1, "no pointer is on it now: it ends")
        #expect(!notice.isHeld && !notice.isTimerRunning)
    }

    /// A notice the pointer still rests on when its time is up gets its full time again, as often as it is up; once
    /// the pointer is found gone, it ends.
    @Test func aNoticeThePointerStaysOnGetsItsFullTimeAgain() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var pointerOn = true
        notice.pointerIsOn = { _ in pointerOn }
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.text = "Opened in WebKit"
        notice.restartTimer()
        try await clock.waitForSleeper()
        notice.pointerChanged(true)
        for _ in 0..<3 { try await Self.advance(clock, by: .seconds(5)) }
        #expect(timeouts == 0, "still under the pointer at each time-up, it stays")
        #expect(notice.isHeld && notice.isTimerRunning)
        pointerOn = false
        try await Self.advance(clock, by: .seconds(5))
        #expect(timeouts == 1, "the pointer is found gone at the next time-up: it ends")
    }

    /// An exit that restarted the full time just as the old time was up wins: the notice gets the full time.
    @Test func anExitRightAtTheTimeUpGetsTheFullTime() async throws {
        let clock = ManualClock()
        let notice = BrowserNoticeView(clock: clock)
        var timeouts = 0
        notice.onTimeout = { timeouts += 1 }
        notice.restartTimer()
        try await clock.waitForSleeper()
        notice.pointerChanged(true)
        clock.advance(by: .seconds(5))  // the old time is up; its fire has not reached the main actor yet
        notice.pointerChanged(false)  // the exit restarts the full time first
        await Self.settle()
        #expect(timeouts == 0, "the replaced time-up does nothing")
        try await Self.advance(clock, by: .seconds(5))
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

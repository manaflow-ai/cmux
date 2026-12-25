import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// When a browser card's picture is taken from the Mac without opening its tab: the rules of
/// `BrowserCardQueue`, with no Mac.
@Suite(.timeLimit(.minutes(2))) struct BrowserCardQueueTests {
    private let page = URL(string: "https://example.com/docs")!

    @Test func runsOnlyWhileTheGridOrAPageRests() {
        // A page at rest (the grid covered).
        #expect(BrowserCardQueue(onScreen: true).mayRun)
        // The grid at rest.
        #expect(BrowserCardQueue(onScreen: true, gridShown: true, gridIdle: true).mayRun)
        // The grid zooming in or building (not idle yet), scrolling, or a card opening.
        #expect(!BrowserCardQueue(onScreen: true, gridShown: true, gridIdle: false).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, gridShown: true, gridIdle: true, gridScrolling: true).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, gridShown: true, gridIdle: true, leavingGrid: true).mayRun)
    }

    @Test func neverInTheBackgroundInLowPowerModeOrWhenHot() {
        #expect(!BrowserCardQueue(onScreen: false).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, sceneActive: false).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, lowPower: true).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, hot: true).mayRun)
        #expect(!BrowserCardQueue(onScreen: true, gridShown: true, gridIdle: true, lowPower: true).mayRun)
    }

    @Test func aTabWithNoPictureNeedsOne() {
        #expect(BrowserCardQueue.need(.init(address: page, hasPicture: false), now: 1000) == .missing)
    }

    @Test func aTabThePersonOpenedOrShowsOnTheIPhoneIsNeverCaptured() {
        // Its own page was opened since the launch: its card is that page as the person left it.
        #expect(BrowserCardQueue.need(.init(address: page, hasPicture: false, opened: true), now: 1000) == nil)
        #expect(BrowserCardQueue.need(.init(address: page, hasPicture: true, pictureSource: "https://other.example/", takenAt: 0, opened: true),
                                      now: 100_000) == nil)
        // Open on iPhone, or a tab its Mac has not made yet.
        #expect(BrowserCardQueue.need(.init(address: page, hasPicture: false, ownPage: true), now: 1000) == nil)
    }

    @Test func aFreshPictureIsKeptUnlessTheMacsAddressChanged() {
        let fresh = BrowserCardQueue.Card(address: page, hasPicture: true, pictureSource: page.absoluteString, takenAt: 1000)
        #expect(BrowserCardQueue.need(fresh, now: 1000 + BrowserCardQueue.refreshAfter - 1) == nil)
        #expect(BrowserCardQueue.need(fresh, now: 1000 + BrowserCardQueue.refreshAfter) == .old)
        var moved = fresh
        moved.address = URL(string: "https://example.com/other")
        #expect(BrowserCardQueue.need(moved, now: 1001) == .addressChanged)
        // The tab's own page as the person left it (an earlier launch): kept however old, until
        // its Mac lists another address.
        var own = fresh
        own.ownPicture = true
        #expect(BrowserCardQueue.need(own, now: 1_000_000) == nil)
        own.address = URL(string: "https://example.com/other")
        #expect(BrowserCardQueue.need(own, now: 1001) == .addressChanged)
        // A picture with nothing said of it (this launch's own stream, an older Mac) stays.
        #expect(BrowserCardQueue.need(.init(address: page, hasPicture: true), now: 1_000_000) == nil)
    }

    @Test func aFailedCaptureWaitsBeforeItIsTriedAgain() {
        let failed = BrowserCardQueue.Card(address: page, hasPicture: false, failedAt: 1000)
        #expect(BrowserCardQueue.need(failed, now: 1000 + BrowserCardQueue.retryAfter - 1) == nil)
        #expect(BrowserCardQueue.need(failed, now: 1000 + BrowserCardQueue.retryAfter) == .missing)
    }

    @Test func onlyAnOrdinaryPageViewIsLoaded() {
        for ok in ["https://example.com/", "http://localhost:3000/app", "https://example.org/wiki/Tab_(interface)",
                   "https://example.com/search?q=keyboard&page=2", "https://example.com/blog/resetting-your-router"] {
            #expect(BrowserCardQueue.loadable(URL(string: ok)), "\(ok)")
        }
        for no in ["about:blank", "file:///Users/someone/index.html", "data:text/html,hi", "chrome://settings", "zoommtg://join",
                   "https://user:secret@example.com/", "https://example.com/login?token=abc", "https://example.com/cb?code=1&state=2",
                   "https://example.com/unsubscribe/123", "https://example.com/account/logout", "https://example.com/reset?k=1",
                   "https://example.com/a?api_key=1", "https://example.com/oauth/callback"] {
            #expect(!BrowserCardQueue.loadable(URL(string: no)), "\(no)")
        }
        #expect(!BrowserCardQueue.loadable(nil))
        #expect(BrowserCardQueue.need(.init(address: URL(string: "https://example.com/login?token=abc"), hasPicture: false), now: 0) == nil)
    }

    @Test func missingPicturesComeFirstThenBuiltCardsThenNearestTheActiveTab() {
        // Tabs 0...6; tab 3 is active; 1 has a picture; 5 is old; 6 moved.
        let needs: [BrowserCardQueue.Need?] = [.missing, nil, .missing, nil, .missing, .old, .addressChanged]
        #expect(BrowserCardQueue.order(needs: needs, active: 3) == [2, 4, 0, 6, 5])
        // Cards built in the grid (on or near the screen) go before a nearer card that is not.
        #expect(BrowserCardQueue.order(needs: needs, near: [0, 5], active: 3) == [0, 2, 4, 6, 5])
        #expect(BrowserCardQueue.order(needs: [nil, nil], active: 0).isEmpty)
    }

    @Test func aVisitStartsAtMostFourCaptures() {
        #expect(BrowserCardQueue.perVisit == 4)
        #expect(BrowserCardQueue.hasBudget(started: 3))
        #expect(!BrowserCardQueue.hasBudget(started: 4))
    }
}

/// When one capture has its picture (`BrowserCardCaptureProgress`).
@Suite(.timeLimit(.minutes(2))) struct BrowserCardCaptureProgressTests {
    private let target = "https://example.com/"

    @Test func itWaitsForTheMacToOpenThePageThenGivesUp() {
        let progress = BrowserCardCaptureProgress(target: target, startedAt: 100)
        #expect(progress.verdict(at: 101) == .wait(until: 100 + BrowserCardCaptureProgress.openCap))
        #expect(progress.verdict(at: 100 + BrowserCardCaptureProgress.openCap) == .fail("the Mac did not open the page in time"))
    }

    @Test func thePictureIsTakenASettleAfterTheLoadEndedAndPainted() {
        var progress = BrowserCardCaptureProgress(target: target, startedAt: 100)
        // The host's blank page reports and paints before the navigation: neither counts.
        progress.page(url: "about:blank", loading: false, at: 100.5)
        progress.painted()
        progress.navigated(at: 101)
        progress.page(url: "about:blank", loading: false, at: 101.1)
        #expect(progress.verdict(at: 101.2) == .wait(until: 101 + BrowserCardCaptureProgress.loadCap))
        progress.page(url: target, loading: true, at: 101.3)
        progress.painted()
        #expect(progress.verdict(at: 101.4) == .wait(until: 101 + BrowserCardCaptureProgress.loadCap))
        progress.page(url: target, loading: false, at: 102)
        #expect(progress.verdict(at: 102.1) == .wait(until: 102 + BrowserCardCaptureProgress.settle))
        #expect(progress.verdict(at: 102 + BrowserCardCaptureProgress.settle) == .take)
    }

    @Test func aLoadThatStartsAgainIsWaitedForAgain() {
        var progress = BrowserCardCaptureProgress(target: target, startedAt: 0)
        progress.navigated(at: 1)
        progress.page(url: target, loading: true, at: 1.1)
        progress.painted()
        progress.page(url: target, loading: false, at: 2)
        // A redirect: the page loads again.
        progress.page(url: "https://example.com/home", loading: true, at: 2.2)
        #expect(progress.verdict(at: 3) == .wait(until: 1 + BrowserCardCaptureProgress.loadCap))
        progress.page(url: "https://example.com/home", loading: false, at: 3.5)
        #expect(progress.verdict(at: 3.5 + BrowserCardCaptureProgress.settle) == .take)
    }

    @Test func aPageThatNeverFinishesIsTakenAsItIsAtTheCap() {
        var progress = BrowserCardCaptureProgress(target: target, startedAt: 0)
        progress.navigated(at: 1)
        progress.page(url: target, loading: true, at: 1.2)
        progress.painted()
        #expect(progress.verdict(at: 1 + BrowserCardCaptureProgress.loadCap) == .take)
    }

    @Test func aPageThatNeverPaintsFails() {
        var progress = BrowserCardCaptureProgress(target: target, startedAt: 0)
        progress.navigated(at: 1)
        progress.page(url: target, loading: true, at: 1.2)
        #expect(progress.verdict(at: 1 + BrowserCardCaptureProgress.loadCap) == .fail("the page did not load in time"))
        // Loaded, and nothing drawn: still no picture to take.
        progress.page(url: target, loading: false, at: 2)
        #expect(progress.verdict(at: 5) == .wait(until: 1 + BrowserCardCaptureProgress.loadCap))
    }
}

import Foundation
import Testing
#if os(iOS)
import UIKit
#endif
@testable import CmuxMobileTerminal

/// D5 / T-TABS-02: a tab never opened in this launch showed "Connecting to
/// <Mac>…" with a spinner in the grid forever (its session starts only when
/// its page is built). Its card shows its saved frame or the static placeholder instead.
@Suite struct TerminalTabCardTests {
    @Test func aNeverOpenedTabShowsNoSpinner() {
        #expect(!TerminalConnectionState.connecting(mac: "Mac").cardShowsConnecting(sessionStarted: false))
    }

    @Test func anOpenedTabStillShowsItsConnectionState() {
        #expect(TerminalConnectionState.connecting(mac: "Mac").cardShowsConnecting(sessionStarted: true))
        #expect(TerminalConnectionState.reattaching(mac: nil).cardShowsConnecting(sessionStarted: true))
        #expect(!TerminalConnectionState.attached.cardShowsConnecting(sessionStarted: true))
    }
}

/// Verifier D5 (round 3, T-TABS-02): a tab not opened in this launch showed a
/// black card with only a cursor for minutes with the link up: its saved
/// frame from an earlier launch was a blank screen. Its card shows the Mac's
/// screen as text (`read-screen`) once fetched; a live page's own snapshot
/// still wins once the tab was opened.
@Suite struct TerminalCardContentTests {
    @Test func aNeverOpenedTabShowsTheMacsScreenOverASavedFrame() {
        #expect(TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: true,
                                           screenText: "$ ls\nREADME.md") == .screenText)
    }

    @Test func anOpenedTabShowsItsLiveSnapshot() {
        #expect(TerminalCardContent.choose(sessionStarted: true, connecting: false, hasSnapshot: true,
                                           screenText: "$ ls") == .snapshot)
        #expect(TerminalCardContent.choose(sessionStarted: true, connecting: true, hasSnapshot: true,
                                           screenText: nil) == .connecting)
    }

    @Test func blankScreenTextIsNotContent() {
        #expect(TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: true,
                                           screenText: "\n  \n") == .savedFrame)
        #expect(TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: false,
                                           screenText: nil) == .placeholder)
    }
}

/// VERIFY-round8 Claim 8 / T-TABS-01: at the first grid open after a launch an
/// inactive card showed a saved frame from an earlier session (old Codex
/// output) as current while the Mac had moved on. A saved frame of a tab not
/// opened in this launch is only a stand-in until the Mac's screen arrives,
/// and the grid's opening asks the Mac again.
@Suite struct TerminalCardStaleFrameTests {
    @Test func aSavedFrameIsNotShownAsCurrent() {
        // The Mac has not answered yet: the saved frame is marked as not current.
        #expect(TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: true,
                                           screenText: nil) == .savedFrame)
        #expect(TerminalCardContent.savedFrame.isCurrent == false)
        #expect(TerminalCardContent.snapshot.isCurrent && TerminalCardContent.screenText.isCurrent)
    }

    @Test func theGridOpeningAsksTheMacAgain() {
        var refresh = TerminalCardScreenRefresh()
        let t0 = Date(timeIntervalSince1970: 1000)
        let asked1 = refresh.begin("s1", now: t0) != nil
        #expect(asked1)
        // A card rebuilt within 3 s does not ask again ...
        let asked2 = refresh.begin("s1", now: t0.addingTimeInterval(1)) != nil
        #expect(!asked2)
        // ... but the grid opening does.
        let asked3 = refresh.begin("s1", now: t0.addingTimeInterval(1), gridOpening: true) != nil
        #expect(asked3)
    }

    @Test func aFailedReadIsAskedAgainAtTheNextBuild() {
        var refresh = TerminalCardScreenRefresh()
        let t0 = Date(timeIntervalSince1970: 1000)
        let asked4 = refresh.begin("s1", now: t0) != nil
        #expect(asked4)
        // The link was not up yet: no answer. The next card build asks again
        // instead of keeping the saved frame for the throttle's sake.
        refresh.failed("s1", request: 1)
        let asked5 = refresh.begin("s1", now: t0.addingTimeInterval(0.5)) != nil
        #expect(asked5)
    }
}

/// Round 11 A6: card reads are ordered: a slower old reply never replaces
/// a newer card text, and an old failure never clears a newer read's time.
@Suite struct TerminalCardScreenRefreshOrderTests {
    @Test func anOlderReplyAfterANewerOneIsDropped() throws {
        var refresh = TerminalCardScreenRefresh()
        let t0 = Date(timeIntervalSince1970: 1000)
        let oldAsk = refresh.begin("s1", now: t0)
        let old = try #require(oldAsk)
        let newAsk = refresh.begin("s1", now: t0.addingTimeInterval(1), gridOpening: true)
        let new = try #require(newAsk)
        let newKept = refresh.finished("s1", request: new)
        let oldKept = refresh.finished("s1", request: old)
        #expect(newKept)
        #expect(!oldKept)
    }

    @Test func aCardBuildWhileAReadIsOutAsksNothing() {
        var refresh = TerminalCardScreenRefresh()
        let t0 = Date(timeIntervalSince1970: 1000)
        let first = refresh.begin("s1", now: t0)
        #expect(first != nil)
        // 4 s later the first read has not answered: no second one.
        let second = refresh.begin("s1", now: t0.addingTimeInterval(4))
        #expect(second == nil)
    }

    @Test func anOldFailureKeepsTheNewerReadsTime() throws {
        var refresh = TerminalCardScreenRefresh()
        let t0 = Date(timeIntervalSince1970: 1000)
        let oldAsk = refresh.begin("s1", now: t0)
        let old = try #require(oldAsk)
        let newAsk = refresh.begin("s1", now: t0.addingTimeInterval(1), gridOpening: true)
        let new = try #require(newAsk)
        refresh.failed("s1", request: old)
        let newKept = refresh.finished("s1", request: new)
        #expect(newKept)
        let again = refresh.begin("s1", now: t0.addingTimeInterval(2))
        #expect(again == nil)
    }
}

/// VERIFY-round5 V5-6 / T-TABS-01: a grid card shows the top of the page
/// (TabsKit lays a page-sized card out top-aligned in a 177 x 249.3 card),
/// so the newest rows and the agent's prompt were cut off. The snapshot is
/// placed so its bottom is the card's bottom edge.
@Suite struct TerminalCardCropTests {
    @Test func theCardShowsTheBottomOfThePage() {
        let crop = TerminalCardCrop(width: 402, imageHeight: 874)
        #expect(abs(crop.visibleHeight - 402 * 249.3 / 177) < 0.01)
        // The image moves up by what the card cannot show.
        #expect(abs(crop.imageTop - (crop.visibleHeight - 874)) < 0.01)
        // A short image is not moved.
        #expect(TerminalCardCrop(width: 402, imageHeight: 300).imageTop == 0)
    }

    /// iPhone Duo's inner display: TabsKit's card takes the page's own aspect there
    /// (`tabsKitCardAspect`), so the card shows the whole page, from its top, as the page shows
    /// it: nothing cut and no empty band under a page wider than an iPhone's.
    @Test func aCardOfThePagesShapeShowsAllOfIt() {
        for page in [CGSize(width: 590, height: 669), CGSize(width: 951, height: 669), CGSize(width: 349, height: 951)] {
            let crop = TerminalCardCrop(width: page.width, imageHeight: page.height, aspect: page.height / page.width)
            #expect(abs(crop.visibleHeight - page.height) < 0.01)
            #expect(crop.imageTop == 0)
        }
    }

    /// V5-6 (round 7): the band under the composer is the page's toolbar
    /// inset, blank in a snapshot; the card ends at the composer instead.
    @Test func theCardEndsAtTheComposerNotTheToolbarBand() {
        let crop = TerminalCardCrop(width: 402, imageHeight: 874, bottomTrim: 82)
        #expect(abs(crop.imageTop - (crop.visibleHeight - (874 - 82))) < 0.01)
        // Never past the image's top.
        #expect(TerminalCardCrop(width: 402, imageHeight: 500, bottomTrim: 82).imageTop == 0)
    }

    /// 2026-12-14: the page shrank onto its card showing its top rows, and the card cut to the
    /// newest rows in the frame the zoom landed (and cut back as it left): the card placed its
    /// frame itself and the page knew nothing of it. TabsKit moves both now: the frame is drawn
    /// from the page's top and the kit's offset is exactly the card's crop, so the settled card is
    /// where it always was and the zoom gets there with its scale.
    @Test func theKitsOffsetIsTheCardsOwnCrop() {
        let crop = TerminalCardCrop(width: 402, imageHeight: 874, bottomTrim: 82)
        #expect(crop.anchorOffset > 100)
        // Drawn from the top and moved by the kit: the same place as the card's own crop.
        #expect(TerminalCardCrop.top(crop, asPage: true) - crop.anchorOffset == crop.imageTop)
        // Halfway to the card the page has moved half of it (TabsKit's `cardAnchorFraction`).
        #expect(abs(0.5 * crop.anchorOffset - (874 - 82 - crop.visibleHeight) / 2) < 0.01)
        // A frame the card shows whole, and a card of the page's own shape, are not moved.
        #expect(TerminalCardCrop(width: 402, imageHeight: 500, bottomTrim: 82).anchorOffset == 0)
        #expect(TerminalCardCrop(width: 590, imageHeight: 669, aspect: 669.0 / 590).anchorOffset == 0)
    }

    /// I22 (Aziz, 2026-12-03, a real phone: the dock's cards were empty): a frozen preview is laid
    /// out at the page's size and shows the frame where the page shows it, its top on the card's
    /// top, so a fresh shell's prompt on the page's first rows is on the card. The grid's card keeps
    /// its bottom-aligned crop.
    @Test func aFrozenPreviewShowsTheFrameWhereThePageDoes() {
        let crop = TerminalCardCrop(width: 402, imageHeight: 874, bottomTrim: 82)
        #expect(TerminalCardCrop.top(crop, asPage: true) == 0)
        #expect(TerminalCardCrop.top(crop, asPage: false) == crop.imageTop)
        #expect(crop.imageTop < -100, "the grid's crop moves a page-sized frame up past its first rows")
    }
}

/// D11: a kill without backgrounding relaunched to no saved frame. The save
/// on output ran in the same turn as the first output batch, before Ghostty
/// presented it, so a tab whose replay was its only output saved the frame
/// from before the replay. Every save now waits for the frame (0.5 s) and
/// saves at most every 3 s.
@Suite struct TerminalFrameSaveScheduleTests {
    /// Round 8: a 370 ms render every 3 s while output streamed.
    @Test func noSaveWhileOutputStreamsUntilTheMaxWait() {
        #expect(TerminalFrameSaveSchedule.remainingWait(sinceLastOutput: 0.02, sinceRequested: 3) != nil)
        #expect(TerminalFrameSaveSchedule.remainingWait(sinceLastOutput: 0.6, sinceRequested: 3) == nil)
        #expect(TerminalFrameSaveSchedule.remainingWait(sinceLastOutput: 0.02, sinceRequested: 15) == nil)
    }

    @Test func theFirstSaveWaitsForTheFrameToBePresented() {
        #expect(TerminalFrameSaveSchedule.delay(sinceLastSave: .infinity) == 0.5)
        #expect(TerminalFrameSaveSchedule.delay(sinceLastSave: 10) == 0.5)
        #expect(TerminalFrameSaveSchedule.delay(sinceLastSave: 1) == 2)
    }
}

/// I22 (Aziz, 2026-12-03): the quick slide dock's preview of a terminal showed the Mac's
/// 120-column screen as text shrunk to fit the phone's width, a tiny terminal in the card's corner,
/// and sometimes an empty card. A frozen preview shows the page's own frame where there is one and
/// draws text at the page's font size.
@MainActor @Suite struct TerminalFrozenPreviewTests {
    @Test func aFrozenPreviewShowsThePagesFrameOverTheMacsText() {
        #expect(TerminalCardContent.screenText.preferringFrame(hasSnapshot: true, started: true) == .snapshot)
        #expect(TerminalCardContent.screenText.preferringFrame(hasSnapshot: true, started: false) == .savedFrame)
        #expect(TerminalCardContent.connecting.preferringFrame(hasSnapshot: true, started: true) == .snapshot)
        #expect(TerminalCardContent.snapshot.preferringFrame(hasSnapshot: true, started: true) == .snapshot)
    }

    @Test func withNoFrameAFrozenPreviewChoosesAsTheGridDoes() {
        #expect(TerminalCardContent.screenText.preferringFrame(hasSnapshot: false, started: false) == .screenText)
        #expect(TerminalCardContent.placeholder.preferringFrame(hasSnapshot: false, started: true) == .placeholder)
    }

    #if os(iOS)
    // TerminalCardScreenText is a view of the iOS-only TerminalTabPage.swift.
    @Test func aFrozenPreviewDrawsTextAtThePagesFontSize() {
        // A 120-column Mac screen on a 430-point page: the grid's fit is 5 points, the page's 12.
        #expect(abs(TerminalCardScreenText.fontSize(width: 430, columns: 120, pageFont: false) - 418.0 / 72) < 0.01)
        #expect(TerminalCardScreenText.fontSize(width: 430, columns: 120, pageFont: true) >= 9)
    }
    #endif
}

#if os(iOS)
/// I22: a blank still (a page whose surface drew nothing) never replaces a card that shows rows.
@Suite struct TerminalBlankStillTests {
    @Test func aOneColorFrameIsBlank() {
        let size = CGSize(width: 40, height: 40)
        let blank = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.black.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
        }
        let drawn = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.black.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill(); ctx.fill(CGRect(x: 4, y: 4, width: 20, height: 6))
        }
        #expect(TerminalFrameKeep.isBlank(blank))
        #expect(!TerminalFrameKeep.isBlank(drawn))
    }
}
#endif

import Foundation
import Testing
@testable import CmuxMobileTerminal
#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
#endif

/// A terminal not opened in this launch, opened from the tab grid: its card showed the Mac's
/// screen as text, and the page that takes the card's place keeps that text until it has drawn
/// the Mac's rows. Before, the landing swapped the text for the skeleton, then an empty page with
/// a cursor, then the rows (2026-12-15).
@Suite struct TerminalCardTextHoldTests {
    /// A hold begun for a text card opened from the grid.
    private func held() -> TerminalCardTextHold {
        var hold = TerminalCardTextHold()
        _ = hold.begin(openedFromGrid: true, card: .screenText)
        return hold
    }

    /// What `events` do to a hold, one answer each: whether the hold ended with it.
    private func ends(_ hold: inout TerminalCardTextHold, _ events: TerminalCardTextHold.Event...) -> [Bool] {
        events.map { hold.take($0) }
    }

    @Test func onlyATextOrFrameCardOpenedFromTheGridIsHeld() {
        var hold = TerminalCardTextHold()
        #expect(!hold.holds)
        let opened = hold.begin(openedFromGrid: true, card: .screenText)
        #expect(opened)
        #expect(hold.holds)
        // A page made any other way (a swipe, a new tab, a cold launch) shows what it showed before.
        let swiped = hold.begin(openedFromGrid: false, card: .screenText)
        #expect(!swiped)
        #expect(!hold.holds)
        // A card that showed a frame kept of the page is held too: the page keeps that frame.
        let framed = hold.begin(openedFromGrid: true, card: .savedFrame)
        #expect(framed)
        #expect(hold.holds)
        let framedSwiped = hold.begin(openedFromGrid: false, card: .savedFrame)
        #expect(!framedSwiped)
        // A card with neither showed its loading mark, and the page holds that too.
        let marked = hold.begin(openedFromGrid: true, card: .placeholder)
        #expect(marked)
        let markedSwiped = hold.begin(openedFromGrid: false, card: .placeholder)
        #expect(!markedSwiped)
        // A page already opened in this launch or the connecting state: nothing to keep.
        for card in [TerminalCardContent.snapshot, .connecting] {
            let other = hold.begin(openedFromGrid: true, card: card)
            #expect(!other, "\(card)")
            #expect(!hold.holds)
        }
    }

    /// The rows end the hold once a frame that shows them is on screen: parsed but not drawn, the
    /// page is empty with a cursor. The first frame after them can be one drawn before them (the
    /// terminal draws on its own thread), so the second one ends the hold.
    @Test func theSecondFrameAfterTheMacsRowsEndsIt() {
        var hold = held()
        let step1 = ends(&hold, .framePresented, .framePresented, .settled)
        #expect(step1 == [false, false, false], "frames of the empty terminal, before any rows")
        #expect(hold.holds && !hold.awaitsNextFrame)
        let step2 = ends(&hold, .rowsPlaced)
        #expect(step2 == [false], "the rows are parsed, not on screen yet")
        #expect(hold.holds && !hold.awaitsNextFrame)
        let step3 = ends(&hold, .framePresented)
        #expect(step3 == [false], "this frame may have been drawn before the rows")
        #expect(hold.holds && hold.awaitsNextFrame)
        let step4 = ends(&hold, .framePresented)
        #expect(step4 == [true])
        #expect(!hold.holds && !hold.awaitsNextFrame)
        // Over: nothing ends it twice.
        let step5 = ends(&hold, .framePresented, .rowsPlaced, .settled, .capPassed)
        #expect(step5 == [false, false, false, false])
    }

    /// A screen that draws one frame and no other ends the hold a moment later.
    @Test func aScreenThatDrawsOnlyOneFrameEndsItWhenSettled() {
        var hold = held()
        let early = ends(&hold, .rowsPlaced, .settled)
        #expect(early == [false, false], "no frame after the rows yet")
        let step = ends(&hold, .framePresented, .settled)
        #expect(step == [false, true])
        #expect(!hold.holds)
        #expect(TerminalCardTextHold.settle > 0 && TerminalCardTextHold.settle <= 0.3)
        // Rows placed again (a second batch) do not start the count over.
        var again = held()
        let more = ends(&again, .rowsPlaced, .framePresented, .rowsPlaced, .framePresented)
        #expect(more == [false, false, false, true])
    }

    /// A link that brings no rows gives the page back to its waiting state.
    @Test func theCapEndsItWithNoRows() {
        var hold = held()
        let capped = ends(&hold, .framePresented, .capPassed)
        #expect(capped == [false, true])
        #expect(!hold.holds)
        var late = held()
        let step6 = ends(&late, .rowsPlaced, .capPassed)
        #expect(step6 == [false, true], "rows parsed and never presented: the cap ends it too")
        #expect(TerminalCardTextHold.cap >= 1.5 && TerminalCardTextHold.cap <= 2.5, "about 2 s")
    }

    /// A page made again holds from the start: rows of the hold before do not count.
    @Test func aNewHoldWaitsForItsOwnRows() {
        var hold = held()
        let step7 = ends(&hold, .rowsPlaced)
        #expect(step7 == [false])
        let again = hold.begin(openedFromGrid: true, card: .screenText)
        #expect(again)
        let step8 = ends(&hold, .framePresented)
        #expect(step8 == [false])
        #expect(hold.holds)
    }

    /// The text dissolves into the rows over the tab zoom's landing dissolve; Reduce Motion cuts.
    @Test func reduceMotionCutsTheDissolve() {
        #expect(TerminalCardTextHold.dissolve(reduceMotion: false) == TerminalCardTextHold.dissolve)
        #expect(TerminalCardTextHold.dissolve > 0 && TerminalCardTextHold.dissolve <= 0.1)
        #expect(TerminalCardTextHold.dissolve(reduceMotion: true) == 0)
        // The hold itself is no motion: it holds with Reduce Motion as without, and ends the same way.
        var hold = held()
        #expect(hold.holds)
        let step9 = ends(&hold, .rowsPlaced, .framePresented, .framePresented)
        #expect(step9 == [false, false, true])
    }
}

#if os(iOS)
/// The same on the page's model: what its cover and its card read (`TerminalModel.heldCardText`).
@MainActor
@Suite struct TerminalHeldCardTextTests {
    private func makeModel() -> TerminalModel {
        TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh",
                      quietStatus: QuietStatusGate(delay: .zero), linkGrace: QuietStatusGate(delay: .zero))
    }

    @Test func thePageKeepsItsCardsTextUntilAFrameOfTheMacsRows() {
        let model = makeModel()
        model.cardScreenText = "demo % ls\nnotes.txt"
        model.pageMade(openedFromGrid: true)
        #expect(model.heldCardText == "demo % ls\nnotes.txt")
        // Output parsed before the attach is not the Mac's screen.
        model.liveOutputDrawn()
        model.framePresented()
        #expect(model.heldCardText != nil)
        model.ingest(.connection(.attached))
        model.framePresented()
        #expect(model.heldCardText != nil, "attached, no rows yet: an empty page with a cursor")
        model.liveOutputDrawn()
        #expect(model.heldCardText != nil, "rows parsed, not yet on screen")
        model.framePresented()
        #expect(model.heldCardText != nil, "the first frame after the rows may be one drawn before them")
        model.framePresented()
        #expect(model.heldCardText == nil)
    }

    /// A screen that draws one frame after its rows and no other: the text goes a moment later.
    @Test func oneFrameAfterTheRowsEndsItOnceSettled() async throws {
        let model = makeModel()
        model.cardScreenText = "demo % ls"
        model.pageMade(openedFromGrid: true)
        model.ingest(.connection(.attached))
        model.liveOutputDrawn()
        model.framePresented()
        #expect(model.heldCardText != nil)
        for _ in 0..<200 where model.heldCardText != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.heldCardText == nil, "settled")
    }

    /// An attached terminal with an empty screen sends no bytes after its reset: placed counts.
    @Test func anEmptyScreenPlacedEndsItToo() {
        let model = makeModel()
        model.cardScreenText = "demo %"
        model.pageMade(openedFromGrid: true)
        model.ingest(.connection(.attached))
        model.mirrorPlaced()
        #expect(model.heldCardText != nil)
        model.framePresented()
        model.framePresented()
        #expect(model.heldCardText == nil)
    }

    @Test func aPageNotOpenedFromTheGridOrWithNoTextHoldsNothing() {
        let swiped = makeModel()
        swiped.cardScreenText = "demo % ls"
        swiped.pageMade(openedFromGrid: false)
        #expect(swiped.heldCardText == nil)
        #expect(!swiped.heldCardMark)
        let blank = makeModel()
        blank.cardScreenText = "  \n "
        blank.pageMade(openedFromGrid: true)
        #expect(blank.heldCardText == nil, "a blank screen is no text card")
        #expect(blank.heldCardMark, "its card showed the loading mark")
        let none = makeModel()
        none.pageMade(openedFromGrid: true)
        #expect(none.heldCardText == nil)
        #expect(none.heldCardMark)
        let unopened = makeModel()
        unopened.pageMade(openedFromGrid: false)
        #expect(!unopened.heldCardMark, "not opened from the grid: no card to land on")
    }

    /// A card with nothing of its terminal showed the loading mark: the page keeps the mark until a
    /// frame of the Mac's rows, as it keeps a card's text. Before, the mark's place was an empty
    /// page with a cursor from the attach until the rows were drawn.
    @Test func thePageKeepsItsCardsLoadingMarkUntilAFrameOfTheMacsRows() {
        let model = makeModel()
        model.pageMade(openedFromGrid: true)
        #expect(model.heldCardMark)
        #expect(model.heldCardText == nil)
        #expect(model.heldCardFrame == nil)
        model.ingest(.connection(.attached))
        model.framePresented()
        #expect(model.heldCardMark, "attached, no rows yet")
        model.liveOutputDrawn()
        model.framePresented()
        #expect(model.heldCardMark, "the first frame after the rows may be one drawn before them")
        model.framePresented()
        #expect(!model.heldCardMark)
    }

    /// A terminal's model is made for its grid card, long before a page of it reaches for the Mac:
    /// its line waits from the page's session, not from the card (the toast said "Connecting to …"
    /// with Retry in the first frames of the zoom that opened the card).
    @Test func theConnectionLineWaitsForThePagesSession() {
        let model = makeModel()
        model.reconnect = {}
        #expect(model.connectionLine == nil, "a card only: no page has asked the Mac for anything")
        #expect(model.pageNotice == nil)
        model.pageSessionStarts()
        #expect(model.connectionLine == "Connecting to Mac Studio…", "the page's session started and the link is not up (no grace here)")
        model.ingest(.connection(.attached))
        #expect(model.connectionLine == nil)
    }

    /// With the link's real grace, a page whose session just started says nothing yet.
    @Test func aPageThatJustStartedSaysNothingWithinTheGrace() {
        let model = TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh")
        model.reconnect = {}
        model.pageSessionStarts()
        #expect(model.connectionLine == nil)
        #expect(LinkNoticeGrace.delay >= .seconds(3), "past the zoom and the first second after it")
    }
}
#endif

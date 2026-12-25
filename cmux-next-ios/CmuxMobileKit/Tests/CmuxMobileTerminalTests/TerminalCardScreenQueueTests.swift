import Foundation
import Testing
@testable import CmuxMobileTerminal
#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import UIKit
#endif

/// Every terminal card that was built sent its own `read-screen` at once, each on a channel of
/// its own: twenty terminals, twenty channels when the list arrived and twenty more when the grid
/// opened. The reads go out one at a time for the app, the cards the grid built first, and only
/// for a tab that has no frame of its page and that the Mac did not park.
@Suite struct TerminalCardScreenQueueTests {
    typealias Queue = TerminalCardScreenQueue<String>
    static let wants = Queue.Facts(parked: false, hasFrame: false)

    @Test func oneReadIsOutAtATime() {
        var queue = Queue()
        for id in ["a", "b", "c"] { queue.ask(id, rank: .grid, facts: Self.wants) }
        let sent1 = queue.next { _ in Self.wants }.send
        #expect(sent1 == "a")
        // "a" has not answered: nothing more goes out, however often it is asked.
        let sent2 = queue.next { _ in Self.wants }.send
        #expect(sent2 == nil)
        #expect(queue.inFlight == "a")
        queue.finished("a")
        let sent3 = queue.next { _ in Self.wants }.send
        #expect(sent3 == "b")
        let sent4 = queue.next { _ in Self.wants }.send
        #expect(sent4 == nil)
        queue.finished("b")
        let sent5 = queue.next { _ in Self.wants }.send
        #expect(sent5 == "c")
        queue.finished("c")
        let sent6 = queue.next { _ in Self.wants }.send
        #expect(sent6 == nil)
        #expect(queue.inFlight == nil)
    }

    @Test func aBuiltCardGoesBeforeTheGridsAsksAndThoseBeforePreparedOnes() {
        var queue = Queue()
        queue.ask("prepared-1", rank: .prepared, facts: Self.wants)
        queue.ask("prepared-2", rank: .prepared, facts: Self.wants)
        queue.ask("grid-1", rank: .grid, facts: Self.wants)
        queue.ask("grid-2", rank: .grid, facts: Self.wants)
        queue.ask("card-1", rank: .card, facts: Self.wants)
        queue.ask("card-2", rank: .card, facts: Self.wants)
        // A card the grid built that was already waiting moves up, behind the cards built before it.
        queue.ask("prepared-2", rank: .card, facts: Self.wants)
        var order: [String] = []
        while let id = queue.next({ _ in Self.wants }).send {
            order.append(id)
            queue.finished(id)
        }
        #expect(order == ["card-1", "card-2", "prepared-2", "grid-1", "grid-2", "prepared-1"])
    }

    @Test func aParkedTabOrOneWithAFrameIsNeverAsked() {
        var queue = Queue()
        let parked = queue.ask("parked", rank: .card, facts: .init(parked: true, hasFrame: false))
        let framed = queue.ask("framed", rank: .card, facts: .init(parked: false, hasFrame: true))
        #expect(!parked)
        #expect(!framed)
        #expect(queue.waitingCount == 0)
        let sent7 = queue.next { _ in Self.wants }.send
        #expect(sent7 == nil)
    }

    /// The facts are read again when the read would go: a tab that got its frame, or that the
    /// Mac parked, while it waited is dropped, not read.
    @Test func aTabThatGotAFrameWhileWaitingIsDropped() {
        var queue = Queue()
        for id in ["a", "b", "c", "d"] { queue.ask(id, rank: .grid, facts: Self.wants) }
        let first = queue.next { _ in Self.wants }
        #expect(first.send == "a" && first.dropped.isEmpty)
        queue.finished("a")
        let next = queue.next { id in
            switch id {
            case "b": .init(parked: false, hasFrame: true)
            case "c": .init(parked: true, hasFrame: false)
            default: Self.wants
            }
        }
        #expect(next.send == "d")
        #expect(next.dropped == ["b", "c"])
    }

    @Test func aClosedTabsAskGoesAndAnAnswerForAnotherTabFreesNothing() {
        var queue = Queue()
        queue.ask("a", rank: .grid, facts: Self.wants)
        queue.ask("b", rank: .grid, facts: Self.wants)
        let sent8 = queue.next { _ in Self.wants }.send
        #expect(sent8 == "a")
        queue.remove("b")
        queue.finished("b")
        #expect(queue.inFlight == "a")
        queue.finished("a")
        let sent9 = queue.next { _ in Self.wants }.send
        #expect(sent9 == nil)
        // Asked twice while waiting: read once.
        queue.ask("c", rank: .grid, facts: Self.wants)
        queue.ask("c", rank: .grid, facts: Self.wants)
        #expect(queue.waitingCount == 1)
        queue.reset()
        #expect(queue.waitingCount == 0)
    }
}

#if os(iOS)
/// A card that shows a frame kept of the page, opened from the tab grid: the page that takes the
/// card's place keeps that frame until it has drawn the Mac's rows (`TerminalCardTextHold`).
/// Before, the page's kept frame went when the rows were parsed, a frame or two before they were
/// drawn: an empty page with a cursor between the frame and the rows.
@MainActor
@Suite struct TerminalHeldCardFrameTests {
    private func makeModel() -> TerminalModel {
        TerminalModel(session: TerminalShowsCacheTests.Silent(), artifactSource: UnavailableArtifactSource(), title: "zsh",
                      quietStatus: QuietStatusGate(delay: .zero), linkGrace: QuietStatusGate(delay: .zero))
    }

    /// A still of a page `width` points wide (two pixels a point, as the page's stills are).
    private func still(width: CGFloat = 390) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: 600), format: format).image { context in
            UIColor.darkGray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: 600))
        }
    }

    @Test func thePageKeepsItsCardsFrameUntilAFrameOfTheMacsRows() {
        let model = makeModel()
        let frame = still()
        model.restoreLastFrame(frame)
        model.pageMade(openedFromGrid: true)
        #expect(model.heldCardFrame === frame)
        #expect(model.heldCardText == nil)
        model.framePresented()
        model.ingest(.connection(.attached))
        model.mirrorPlaced()
        // The page's own kept frame went with the rows parsed; the card's is still over the page.
        #expect(model.coldFrame == nil)
        #expect(model.heldCardFrame != nil, "rows parsed, not yet on screen")
        model.framePresented()
        #expect(model.heldCardFrame != nil, "the first frame after the rows may be one drawn before them")
        model.framePresented()
        #expect(model.heldCardFrame == nil)
    }

    /// The card showed the frame, not the text that came with it: the frame is what is held.
    @Test func aFrameCardWithScreenTextHoldsTheFrame() {
        let model = makeModel()
        model.restoreLastFrame(still())
        model.cardScreenText = "demo % ls"
        model.cardPageWidth = 390
        model.pageMade(openedFromGrid: true)
        #expect(model.heldCardFrame != nil)
        #expect(model.heldCardText == nil)
    }

    /// A frame kept at another page width gave way to the text on the card: the text is held.
    @Test func aFrameOfAnotherWidthHoldsTheTextItsCardShowed() {
        let model = makeModel()
        model.restoreLastFrame(still(width: 844))
        model.cardScreenText = "demo % ls"
        model.cardPageWidth = 390
        model.pageMade(openedFromGrid: true)
        #expect(model.heldCardFrame == nil)
        #expect(model.heldCardText == "demo % ls")
        #expect(model.cardFramePageWidth == 844)
    }

    @Test func aPageNotOpenedFromTheGridHoldsNoFrame() {
        let model = makeModel()
        model.restoreLastFrame(still())
        model.pageMade(openedFromGrid: false)
        #expect(model.heldCardFrame == nil)
        // Its own kept frame is its waiting state, as before.
        #expect(model.coldFrame != nil)
    }

    /// A kept frame drawn another way (font size, theme) goes from the card and the page.
    @Test func aFrameDrawnAnotherWayIsLetGo() {
        let model = makeModel()
        model.restoreLastFrame(still())
        #expect(model.snapshot != nil && model.coldFrame != nil)
        model.dropKeptFrame()
        #expect(model.snapshot == nil && model.coldFrame == nil)
        #expect(model.frameToKeep() == nil)
    }
}
#endif

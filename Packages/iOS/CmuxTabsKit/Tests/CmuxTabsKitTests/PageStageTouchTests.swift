#if os(iOS)
@testable import CmuxTabsKit
import SwiftUI
import Testing
import UIKit

/// The stage takes a touch only as the settled page. On the settled grid it lies over the active
/// card, and in a flight over whatever the page crosses: a touch there is the grid's (the active
/// card's long press, its tap, a neighbour's), so the stage's own hit test lets it pass, whatever
/// SwiftUI around the island does with it.
@MainActor @Suite(.serialized) struct PageStageTouchTests {
    nonisolated static let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
    /// The active card on the grid at the default text size, and at the largest (wider, taller,
    /// partly off the leading edge).
    nonisolated static let cards = [CGRect(x: 16, y: 120, width: 180, height: 260), CGRect(x: -9, y: 100, width: 227, height: 300)]

    func stage(hitRect: CGRect, phase: TabZoomState.Phase, swiping: Bool = false, editing: Bool = false,
               asCard: Bool = false) -> PageStageView {
        let stage = PageStage()
        stage.islandMade()
        stage.controller.setPages([PageStage.PageSlot(id: AnyHashable("a"), content: AnyView(LazyPage { Color.clear }), x: 0,
                                                      shown: true, active: true)], keep: ["a"], transaction: Transaction())
        let view = stage.controller.stageView
        view.frame = Self.screen
        view.pageSize = Self.screen.size
        view.hitRect = { hitRect }
        view.takesTouches = PageStage.takesTouches(phase: phase, swiping: swiping, editing: editing, asCard: asCard)
        view.layoutIfNeeded()
        return view
    }

    @Test func onlyTheSettledPageTakesTouches() {
        #expect(PageStage.takesTouches(phase: .page, swiping: false, editing: false, asCard: false))
        for phase in [TabZoomState.Phase.overview, .animating, .interactive] {
            #expect(!PageStage.takesTouches(phase: phase, swiping: false, editing: false, asCard: false), "\(phase)")
        }
        #expect(!PageStage.takesTouches(phase: .page, swiping: true, editing: false, asCard: false))
        #expect(!PageStage.takesTouches(phase: .page, swiping: false, editing: true, asCard: false))
        #expect(!PageStage.takesTouches(phase: .page, swiping: false, editing: false, asCard: true))
    }

    @Test(arguments: cards) func theSettledGridTakesEveryTouchOverTheActiveCard(card: CGRect) {
        let view = stage(hitRect: card, phase: .overview)
        let neighbour = card.offsetBy(dx: card.width + 12, dy: 0)
        let gap = CGPoint(x: card.maxX + 6, y: card.midY)
        for point in [CGPoint(x: card.midX, y: card.midY), CGPoint(x: card.maxX - 8, y: card.minY + 8),
                      CGPoint(x: neighbour.midX, y: neighbour.midY), gap] {
            #expect(view.hitTest(point, with: nil) == nil, "the stage took a touch at \(point) on the grid")
        }
    }

    @Test(arguments: cards) func aFlightToTheGridTakesNoTouch(card: CGRect) {
        // Halfway from the screen to the card.
        let mid = CGRect(x: card.minX / 2, y: card.minY / 2, width: (Self.screen.width + card.width) / 2,
                         height: (Self.screen.height + card.height) / 2)
        for phase in [TabZoomState.Phase.animating, .interactive] {
            let view = stage(hitRect: mid, phase: phase)
            #expect(view.hitTest(CGPoint(x: mid.midX, y: mid.midY), with: nil) == nil, "\(phase)")
        }
    }

    @Test func theLandedPageTakesTheTouchAgain() {
        let view = stage(hitRect: Self.screen, phase: .page)
        #expect(view.hitTest(CGPoint(x: 201, y: 437), with: nil) != nil, "the settled page did not take a touch")
        // Outside the clip the page takes nothing, settled or not.
        let card = stage(hitRect: Self.cards[0], phase: .page)
        #expect(card.hitTest(CGPoint(x: 300, y: 700), with: nil) == nil)
    }
}
#endif

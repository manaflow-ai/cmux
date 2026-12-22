#if os(iOS)
@testable import CmuxTabsKit
import SwiftUI
import Testing
import UIKit

/// The page stage lets go of its pages only when the last island showing it leaves: SwiftUI can
/// make the new island before it dismantles the old one, and the stage that comes back keeps its
/// pages. Once torn down, a stage shown again builds them afresh.
@MainActor @Suite(.serialized) struct PageStageTearDownTests {
    final class Weak {
        weak var value: UIViewController?
        init(_ value: UIViewController) { self.value = value }
    }

    func slots(_ ids: [String]) -> [PageStage.PageSlot] {
        ids.enumerated().map { i, id in
            PageStage.PageSlot(id: AnyHashable(id), content: AnyView(LazyPage { Color.clear }), x: CGFloat(i) * 402,
                               shown: true, active: i == 0)
        }
    }

    @Test func aNewIslandBeforeTheOldOneLeavesKeepsThePages() {
        let stage = PageStage()
        stage.islandMade()
        stage.controller.setPages(slots(["a", "b"]), keep: ["a", "b"], transaction: Transaction())
        #expect(stage.controller.children.count == 2)
        // The new island is made, then the old one dismantled.
        stage.islandMade()
        stage.islandDismantled()
        #expect(stage.controller.children.count == 2, "the stage that came back lost its pages")
        #expect(stage.controller.stageView.pageFrames.count == 2)
    }

    @Test func theLastIslandLeavingLetsGoOfEveryPageAndAShownStageBuildsThemAgain() {
        let stage = PageStage()
        stage.islandMade()
        stage.controller.setPages(slots(["a", "b", "c"]), keep: ["a", "b", "c"], transaction: Transaction())
        let built = stage.controller.children.map { Weak($0) }
        #expect(built.count == 3)
        // Neighbours kept out of the window, as while the page zooms: still built, not children.
        stage.controller.setPages(slots(["a"]), keep: ["a", "b", "c"], transaction: Transaction())
        #expect(stage.controller.children.count == 1)
        stage.islandDismantled()
        #expect(stage.controller.children.isEmpty)
        #expect(stage.controller.stageView.pageFrames.isEmpty)
        #expect(stage.controller.stageView.pageView.subviews.isEmpty)
        #expect(built.allSatisfy { $0.value == nil }, "a page the stage let go of is still held")
        // Shown again: every page of the row is built and in the window.
        stage.islandMade()
        stage.controller.setPages(slots(["a", "b"]), keep: ["a", "b"], transaction: Transaction())
        #expect(stage.controller.children.count == 2)
    }
}
#endif

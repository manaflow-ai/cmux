#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Drag to reorder, the list's side (cmux-next-ios/docs/workspace-drag-reorder.md): from the lift
/// to the drop no model from the Macs moves a row; after the drop the row stays where it was dropped
/// until a model shows it there, and a refusal (or the wait's limit) shows the Mac's order animated.
///
/// Each test runs against both lists: the UICollectionView one and the Metal one (`WorkspacesMetalController`),
/// which share the rules (`WorkspacesRowDropHolding`).
@MainActor
@Suite(.serialized) struct WorkspacesDragSettleTests {
    enum ListKind: String, CaseIterable, CustomTestStringConvertible {
        case collection, metal
        var testDescription: String { rawValue }
    }

    struct Host {
        let window: UIWindow
        let list: any WorkspacesDragSettleList
        let view: UIView
        let actions: WorkspacesCollectionActions
    }

    static func model(_ order: [Int]) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = order.map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for index in order { model.items[WorkspacesListModel.rowID("w\(index)")] = WorkspacesApplyPerFrameTests.row(index) }
        return model
    }

    private func host(_ kind: ListKind = .collection) -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list: any WorkspacesDragSettleList
        let view: UIView
        switch kind {
        case .collection:
            let controller = WorkspacesListController(control: WorkspacesListControl())
            view = controller.makeView()
            list = controller
        case .metal:
            let controller = WorkspacesMetalController(control: WorkspacesListControl())
            view = controller.makeView()
            list = controller
        }
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return Host(window: window, list: list, view: view, actions: actions)
    }

    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    private func shown(_ host: Host) -> [String] {
        host.list.shownItemIDs(inSection: "recent").map { String($0.dropFirst("ws.".count)) }
    }

    @Test(arguments: ListKind.allCases) func aMacReorderMidDragWaitsForTheDrop(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model([0, 1, 2, 3, 4]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        // The finger lifted w0 and moves it.
        var drag = RowDrag(id: "ws.w0", item: WorkspacesApplyPerFrameTests.row(0), section: "recent")
        drag.began = true
        host.list.rowDrag = drag
        // The Mac moves w4 to the top, a workspace is added and one renamed: nothing moves now.
        var busy = Self.model([4, 0, 1, 2, 3, 5])
        busy.items["ws.w1"] = WorkspacesApplyPerFrameTests.row(1, title: "renamed")
        host.list.update(model: busy, actions: host.actions, animated: false, membershipKey: 1)
        turn()
        #expect(shown(host) == ["w0", "w1", "w2", "w3", "w4"])
        // The drag ends without a drop: the Mac's order shows.
        host.list.rowDrag = nil
        host.list.releaseHeldModel()
        turn()
        #expect(shown(host) == ["w4", "w0", "w1", "w2", "w3", "w5"])
    }

    @Test(arguments: ListKind.allCases) func theDroppedRowStaysUntilAModelShowsIt(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        // The list moved w0 to the end on the drop.
        host.list.update(model: Self.model([1, 2, 3, 4, 0]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.list.dropSettle = DropSettle(id: "ws.w0", above: "ws.w4", below: nil, hidden: false,
                                          deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        // A model from before the drop (the Mac's list caught up with something else first).
        host.list.update(model: Self.model([0, 1, 2, 3, 4]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(shown(host) == ["w1", "w2", "w3", "w4", "w0"], "a model from before the drop pulled the row back")
        // The Mac's order with the drop (and a new workspace): shown, and the wait is over.
        host.list.update(model: Self.model([1, 2, 3, 4, 0, 5]), actions: host.actions, animated: false, membershipKey: 1)
        turn()
        #expect(shown(host) == ["w1", "w2", "w3", "w4", "w0", "w5"])
        // Shown, and the Mac has not answered: a model without the drop still waits.
        #expect(host.list.dropSettle != nil)
        host.list.update(model: Self.model([0, 1, 2, 3, 4, 5]), actions: host.actions, animated: false, membershipKey: 1)
        turn()
        #expect(shown(host) == ["w1", "w2", "w3", "w4", "w0", "w5"])
        // Taken: the model the list has is the Mac's now.
        host.list.update(model: Self.model([1, 2, 3, 4, 0, 5]), actions: host.actions, animated: false, membershipKey: 1)
        host.list.dropAnswered(id: "ws.w0", accepted: true)
        turn()
        #expect(shown(host) == ["w1", "w2", "w3", "w4", "w0", "w5"])
        #expect(host.list.dropSettle == nil)
    }

    @Test(arguments: ListKind.allCases) func aRefusalAfterTheDropShowedSlidesBackOnTheAnswer(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model([1, 2, 0]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        host.list.dropSettle = DropSettle(id: "ws.w0", above: "ws.w2", below: nil, hidden: false,
                                          deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        // The predicted order shows the drop; then the Mac's own order comes back (the send failed).
        host.list.update(model: Self.model([1, 2, 0]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.list.update(model: Self.model([0, 1, 2]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(shown(host) == ["w1", "w2", "w0"], "the row went back before the answer, as a plain reorder")
        let animated = host.list.animatedApplyCount
        host.list.dropAnswered(id: "ws.w0", accepted: false)
        turn()
        #expect(shown(host) == ["w0", "w1", "w2"])
        #expect(host.list.animatedApplyCount == animated + 1)
    }

    @Test(arguments: ListKind.allCases) func aDropRefusedBeforeAnyModelPutsTheLastModelBack(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model([0, 1, 2]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        // The list moved w0 itself (as `performDropWith` does), and the plan refused it at once.
        host.list.showDropped([ListSectionIDs(id: "recent", items: ["ws.w1", "ws.w2", "ws.w0"])])
        host.list.dropSettle = DropSettle(id: "ws.w0", above: "ws.w2", below: nil, hidden: false,
                                          deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        #expect(shown(host) == ["w1", "w2", "w0"])
        host.list.dropAnswered(id: "ws.w0", accepted: false)
        turn()
        #expect(shown(host) == ["w0", "w1", "w2"])
        // A model patched from the one shown before the drop is compared whole, not patched onto the moved order.
        var patched = Self.model([0, 1, 2])
        patched.items["ws.w1"] = WorkspacesApplyPerFrameTests.row(1, title: "renamed")
        host.list.update(model: patched, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(shown(host) == ["w0", "w1", "w2"])
    }

    @Test(arguments: ListKind.allCases) func aRefusalSlidesTheRowBack(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model([1, 2, 3, 4, 0]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        host.list.dropSettle = DropSettle(id: "ws.w0", above: "ws.w4", below: nil, hidden: false,
                                          deadline: CACurrentMediaTime() + WorkspacesListController.settleLimit)
        host.list.update(model: Self.model([0, 1, 2, 3, 4]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(shown(host).first == "w1")
        let animated = host.list.animatedApplyCount
        host.list.dropAnswered(id: "ws.w0", accepted: false)
        turn()
        #expect(shown(host) == ["w0", "w1", "w2", "w3", "w4"])
        #expect(host.list.animatedApplyCount == animated + 1, "the row went back without sliding")
        #expect(host.list.dropSettle == nil)
    }

    @Test(arguments: ListKind.allCases) func pastTheLimitTheMacsOrderShows(_ kind: ListKind) {
        let host = host(kind)
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model([1, 2, 0]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.list.dropSettle = DropSettle(id: "ws.w0", above: "ws.w2", below: nil, hidden: false, deadline: CACurrentMediaTime() + 0.05)
        host.list.update(model: Self.model([0, 1, 2]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(shown(host) == ["w1", "w2", "w0"])
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        #expect(shown(host) == ["w0", "w1", "w2"])
    }

    @Test func aDropIntoAFoldedGroupIsShownByItsAbsence() {
        let settle = DropSettle(id: "ws.w0", above: nil, below: nil, hidden: true, deadline: 0)
        #expect(WorkspacesListController.shows(settle, in: [ListSectionIDs(id: "recent", items: ["ws.w1"])]))
        #expect(!WorkspacesListController.shows(settle, in: [ListSectionIDs(id: "recent", items: ["ws.w0", "ws.w1"])]))
    }

    /// The gap is the finger's place among rows that stay still: over the row below a gap's middle
    /// it is that gap, and the dragged row's own cell under the finger is its own place, not a
    /// flip back (UIKit's moving placeholder flipped between the two, 2026-12-19).
    @Test func theGapFollowsTheFingerNotThePlaceholder() throws {
        let host = host()
        defer { host.window.isHidden = true }
        let list = try #require(host.list as? WorkspacesListController)
        let view = try #require(host.view as? WorkspacesCollectionView)
        list.update(model: Self.model([0, 1, 2, 3, 4]), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        view.layoutIfNeeded()
        let drag = RowDrag(id: "ws.w4", item: WorkspacesApplyPerFrameTests.row(4), section: "recent")
        func frame(_ item: Int) throws -> CGRect {
            try #require(view.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame)
        }
        // Between w1 and w2: w4 lands before w2 (item 2 of the list without w4).
        let between = try (frame(1).maxY + frame(2).minY) / 2
        #expect(list.destination(at: CGPoint(x: 100, y: between), for: drag, in: view)?.item == 2)
        // Over w2's upper half and lower half.
        #expect(try list.destination(at: CGPoint(x: 100, y: frame(2).midY - 4), for: drag, in: view)?.item == 2)
        #expect(try list.destination(at: CGPoint(x: 100, y: frame(2).midY + 4), for: drag, in: view)?.item == 3)
        // Over w4's own cell: after w3, its own place.
        #expect(try list.destination(at: CGPoint(x: 100, y: frame(4).midY), for: drag, in: view)?.item == 4)
        // Above the first row: the top.
        #expect(list.destination(at: CGPoint(x: 100, y: -40), for: drag, in: view)?.item == 0)
        #expect(WorkspacesListController.dropLineY(above: CGRect(x: 0, y: 0, width: 10, height: 40),
                                                   below: CGRect(x: 0, y: 44, width: 10, height: 40)) == 42)
        #expect(WorkspacesListController.dropLineY(above: nil, below: nil) == nil)
        // At the row's own place the line is at its cell's edge, never across its middle
        // (dogfood, 2026-12-21): top edge to join the group above, bottom edge to leave it.
        let own = CGRect(x: 0, y: 44, width: 10, height: 40)
        #expect(WorkspacesListController.dropLineY(above: CGRect(x: 0, y: 0, width: 10, height: 40),
                                                   below: CGRect(x: 0, y: 88, width: 10, height: 40), own: own, inner: true) == 44)
        #expect(WorkspacesListController.dropLineY(above: CGRect(x: 0, y: 0, width: 10, height: 40),
                                                   below: CGRect(x: 0, y: 88, width: 10, height: 40), own: own, inner: false) == 84)
    }
}

/// What the settle tests drive, in either list.
@MainActor
protocol WorkspacesDragSettleList: WorkspacesRowDropHolding {
    func update(model: WorkspacesListModel, actions: WorkspacesCollectionActions, animated: Bool, membershipKey: Int)
    func shownItemIDs(inSection section: String) -> [String]
    func showDropped(_ sections: [ListSectionIDs])
    var animatedApplyCount: Int { get }
}

extension WorkspacesListController: WorkspacesDragSettleList {}

extension WorkspacesMetalController: WorkspacesDragSettleList {
    func update(model: WorkspacesListModel, actions: WorkspacesCollectionActions, animated: Bool, membershipKey: Int) {
        update(model: model, actions: actions, metal: WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in },
                                                                            accessibility: { _, _, _ in }),
               animated: animated, membershipKey: membershipKey)
    }
}
#endif

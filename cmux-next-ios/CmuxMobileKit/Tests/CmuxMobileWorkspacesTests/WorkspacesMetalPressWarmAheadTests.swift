#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The touch delay's press goes to the screen before the row's warm ahead runs (`WorkspacesList.rowPressBegan`, the
/// terminal's attach): run first, the attach held the press's flush 3 ms longer on a row's first hold (the press probe
/// at d503670f: 5.3 ms from the deadline to the flush, 2.0 ms on later holds).
@MainActor
@Suite(.serialized) struct WorkspacesMetalPressWarmAheadTests {
    private func mounted() -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in UIMenu(children: [UIAction(title: "Rename") { _ in }]) },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return (window, controller, actions)
    }

    private func model() -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let rows = ["m", "n", "o"]
        model.sections = [ListSectionIDs(id: "recent", items: rows.map { WorkspacesListModel.rowID($0) })]
        for id in rows { model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id) }
        model.version = 1
        return model
    }

    private func shown(_ controller: WorkspacesMetalController, _ actions: WorkspacesCollectionActions) throws
        -> MetalListView {
        controller.update(model: model(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        list.drawsRowImagesAtOnce()
        list.setNeedsRedraw()
        _ = list.drawWithCommit()
        return list
    }

    private func center(_ list: MetalListView, _ id: String) throws -> CGPoint {
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil })
        return list.scrollView.convert(CGPoint(x: row.frame.midX, y: row.frame.midY), from: list)
    }

    private func drawnPressed(_ list: MetalListView, _ id: String) -> Bool {
        list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil }?.display.key.state.contains(.pressed) == true
    }

    @Test func theTouchDelaysPressIsSentBeforeTheRowsWarmAhead() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        let point = try center(list, id)
        controller.prepareDue(at: point)
        let serial = list.surface.frameSerial
        var seen: [(drawn: Bool, pressed: Bool, standIn: Bool)] = []
        controller.metal = WorkspacesMetalActions(
            tap: { _, _ in },
            pressBegan: { _, _ in
                seen.append((list.surface.frameSerial > serial, self.drawnPressed(list, id), list.pressImageLayer != nil))
            },
            accessibility: { _, _, _ in }
        )

        controller.pressDue(at: point)

        #expect(seen.count == 1, "warmed ahead once")
        let first = try #require(seen.first)
        #expect(first.drawn && first.pressed, "after the press's frame is drawn")
        #expect(!first.standIn, "and after the stand-in went up and came down with that frame")
        controller.holdPress.touchesEnded([], with: UIEvent())
    }

    /// The menu's ask began the hold (its warm ahead ran then): the touch delay's press that follows keeps it and does
    /// not warm the row ahead again.
    @Test func aHoldTheMenusAskBeganIsWarmedAheadOnce() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try shown(controller, actions)
        let id = WorkspacesListModel.rowID("n")
        let point = try center(list, id)
        var warmed = 0
        controller.metal = WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in warmed += 1 },
                                                  accessibility: { _, _, _ in })
        let interaction = UIContextMenuInteraction(delegate: list)
        _ = list.contextMenuInteraction(interaction, configurationForMenuAtLocation: point)
        #expect(warmed == 1)
        #expect(list.engine.pressedID == id)

        controller.pressDue(at: point)

        #expect(warmed == 1)
        #expect(list.engine.pressedID == id)
        controller.holdPress.touchesEnded([], with: UIEvent())
    }
}
#endif

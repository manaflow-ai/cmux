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

/// A group header's fold as the UIKit list's, frame by frame in the parity run's video (69ac7ef7): the header's press
/// fill (`cmuxPressFill`) is full in the fold's first frame and fades from the next on SwiftUI's default 0.5 s spring,
/// while the rows below move on UIKit's batch spring. The Metal list showed no fill for a quick tap (its press shows
/// after 0.05 s) and cleared a held one at once, and moved its rows on a 0.3 s ease in and out.
@MainActor
@Suite(.serialized) struct WorkspacesMetalFoldPressTests {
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
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return (window, controller, actions)
    }

    private func grouped() -> WorkspacesListModel {
        let group = MacWorkspaceGroup(id: "g", name: "Ship")
        var model = WorkspacesListModel()
        let rows = ["m", "n", "o"]
        model.sections = [ListSectionIDs(id: "recent", items: ["group.g"] + rows.map { WorkspacesListModel.rowID($0) })]
        model.items["group.g"] = .group(WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 2, canEdit: true))
        for id in rows {
            model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id, group: id == "o" ? nil : group)
        }
        model.version = 1
        return model
    }

    private func pressFill(_ row: ListVisibleRow?) -> Bool {
        row?.display.items.contains { $0.tag == WorkspacesMetalController.pressFillTag } == true
    }

    /// The model with the group folded: its rows gone, the loose row kept.
    private func folded() -> WorkspacesListModel {
        var model = grouped()
        model.sections = [ListSectionIDs(id: "recent", items: ["group.g", WorkspacesListModel.rowID("o")])]
        model.items[WorkspacesListModel.rowID("m")] = nil
        model.items[WorkspacesListModel.rowID("n")] = nil
        model.version = 2
        return model
    }

    @Test func aQuickTapHoldsTheHeadersFillUntilTheFoldIsDrawnThenFadesIt() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()
        #expect(!pressFill(list.engine.lastFrame.rows.first { $0.id == "group.g" }))

        list.onSelect?("group.g")
        #expect(list.engine.pressedID == "group.g", "the tap shows the press it ended before")
        #expect(list.drawWithCommit())
        #expect(pressFill(list.engine.lastFrame.rows.first { $0.id == "group.g" }))
        #expect(list.engine.pressedID == "group.g", "held: the fold is not drawn yet")

        // The fold's apply, then its first frame (the fold at its start) and its second (the rows move): the fill is
        // whole in both, as the UIKit list's, whose fill fades from the frame after its rows first move.
        controller.update(model: folded(), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        let first = list.engine.lastFrame.rows.first { $0.id == "group.g" }
        #expect(pressFill(first), "the fill is in the fold's first frame")
        #expect(first?.overrides[WorkspacesMetalController.pressFillTag] == nil, "whole, not fading in")
        #expect(list.engine.pressedID == "group.g", "held through the fold's first frame")
        list.engine.advance(to: max(list.engine.now, CACurrentMediaTime()) + 1.0 / 60)
        #expect(list.drawWithCommit(), "the fold's second frame is asked for")
        let second = list.engine.lastFrame.rows.first { $0.id == "group.g" }
        #expect(pressFill(second) && second?.overrides[WorkspacesMetalController.pressFillTag] == nil,
                "whole in the fold's second frame")
        #expect(list.engine.pressedID == nil, "let go once the fold's second frame is drawn")

        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        let next = try #require(list.engine.lastFrame.rows.first { $0.id == "group.g" })
        #expect(!pressFill(next))
        #expect(next.fadingOut.contains { $0.display.items[$0.item].tag == WorkspacesMetalController.pressFillTag },
                "it fades out from the next frame")
    }

    /// The data path can take longer to fold than the old 250 ms wait: the parity run at 5965d27a showed the Metal
    /// header's fill half faded (237 where the UIKit list's read 221) in the fold's first frame. A fold that comes
    /// 400 ms after the tap, as the UIKit list's unfold did, still finds the fill whole.
    @Test func aTapWhoseFoldComesLateStillFindsItsFillWhole() async throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        // No deadline in the test's time: the 400 ms below is the fold's lateness on the engine's clock, and a loaded
        // host waking it after a 1 s deadline let the fill go before the fold came.
        controller.tapPress.deadline = .seconds(3600)
        list.onSelect?("group.g")
        #expect(list.drawWithCommit())
        try await Task.sleep(for: .milliseconds(400))
        #expect(list.engine.pressedID == "group.g", "held: the fold has not come")
        controller.update(model: folded(), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        let first = list.engine.lastFrame.rows.first { $0.id == "group.g" }
        #expect(pressFill(first), "the fill is in the late fold's first frame")
        #expect(first?.overrides[WorkspacesMetalController.pressFillTag] == nil, "whole")
    }

    /// The engine's clock stands at the last frame drawn: a fill let go after an idle spell faded from there, part
    /// gone by the next frame. It fades from whole.
    @Test func aFillLetGoAfterAnIdleSpellFadesFromWhole() async throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        controller.pressedID = "group.g"
        controller.showPress("group.g")
        #expect(list.drawWithCommit())
        try await Task.sleep(for: .milliseconds(200))
        controller.clearPress()
        #expect(list.drawWithCommit())
        let row = try #require(list.engine.lastFrame.rows.first { $0.id == "group.g" })
        let fading = try #require(row.fadingOut.first { $0.display.items[$0.item].tag == WorkspacesMetalController.pressFillTag })
        #expect(fading.opacity > 0.9, "fades from whole, not \(fading.opacity)")
    }

    /// A tap whose fold never comes (nothing to fold) still lets its fill go.
    @Test func aTapThatFoldsNothingLetsItsFillGo() async throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        // The deadline at once, and the test waits on its task, not on a clock: other suites beside this one hold
        // the main actor, and a sleep past a 1 s deadline read the fill still on in two runs (20261226T000814Z-12439,
        // 20261226T010311Z-95838).
        controller.tapPress.deadline = .zero
        list.onSelect?("group.g")
        #expect(list.drawWithCommit())
        #expect(list.engine.pressedID == "group.g")
        let deadline = try #require(controller.tapPress.task)
        await deadline.value
        #expect(list.engine.pressedID == nil)
        #expect(!controller.tapPress.releases)
    }

    /// The header's wash is `.cmuxPressFill`'s own colour (black at 0.13 on the light page, 221 on the 253 page).
    @Test func theHeadersFillIsThePressFillStylesColour() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: grouped(), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        list.onSelect?("group.g")
        #expect(list.drawWithCommit())
        let header = try #require(list.engine.lastFrame.rows.first { $0.id == "group.g" })
        let fill = try #require(header.display.items.first { $0.tag == WorkspacesMetalController.pressFillTag })
        let traits = UITraitCollection(userInterfaceStyle: list.engine.appearance.isDark ? .dark : .light)
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        UIColor.cmuxMobileFillPressed.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
        #expect(abs(CGFloat(fill.color.a) - a) < 0.005 && abs(CGFloat(fill.color.r) - r) < 0.005, "\(fill.color) against \(a)")
    }

    /// The fill's fade and the rows' move are the UIKit list's curves (fitted to its fold and unfold).
    @Test func theFoldsCurvesAreTheUIKitLists() {
        let motion = WorkspacesMetalController.motion
        #expect(motion.move == .spring(ListSpring(response: 0.3, dampingFraction: 1)))
        #expect(motion.primitiveCurves[WorkspacesMetalController.pressFillTag] == .spring(ListSpring(response: 0.5, dampingFraction: 1)))
        #expect(motion.instantAppears.contains(WorkspacesMetalController.pressFillTag))
    }
}
#endif

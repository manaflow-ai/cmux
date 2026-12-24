#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A change the Mac sends comes with no transaction. The UIKit list's cells still animate the views that change on
/// their own (`.animation(_:value:)`): the status mark on `theme.motion.snap`, the pin, icon and title on
/// `theme.motion.smooth`, the whole row when it turns stale or is archived. At e0cdc228 the Metal list animated these
/// only under a transaction, so a Mac's status or pin change showed at once.
@MainActor
@Suite(.serialized) struct WorkspacesMetalPartMotionTests {
    private func turn(_ seconds: TimeInterval = 0.02) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private struct Host {
        let controller: WorkspacesMetalController
        let list: MetalListView
        let window: UIWindow
        let actions: WorkspacesCollectionActions
    }

    private func host() throws -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        controller.update(model: model(version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        let list = try #require(controller.list)
        list.engine.motion.reduced = false
        settle(list)
        return Host(controller: controller, list: list, window: window, actions: actions)
    }

    /// Six rows; row 1 with `status`, pinned in its group or not.
    private func model(version: Int, status: WorkspaceStatus = .idle, pinned: Bool = false) -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(6, version: version)
        var ws = Workspace(id: "w1", macID: "mac-1", title: "agent 1", directory: "~/p1", branch: "main", tabs: [],
                           lastActivityAt: WorkspacesApplyPerFrameTests.now)
        ws.isPinnedInGroup = pinned
        model.items[WorkspacesListModel.rowID("w1")] = .row(WorkspaceRowModel(
            workspace: ws, status: status, isStale: false, tracksMacData: false, canManage: true, canArrange: true,
            canDuplicate: true, canMoveUp: false, canMoveDown: false))
        return model
    }

    /// Draws until nothing moves (at most a second); returns how long the motion ran.
    @discardableResult
    private func settle(_ list: MetalListView) -> Double {
        let start = CACurrentMediaTime()
        while CACurrentMediaTime() - start < 1 {
            _ = list.engine.frame(at: CACurrentMediaTime())
            if !list.engine.hasMotion { break }
            turn(0.016)
        }
        return CACurrentMediaTime() - start
    }

    @Test func thePartsMoveOnTheCellsCurves() {
        let motion = CmuxMobileMotion()
        #expect(WorkspacesMetalController.snapPart
            == .spring(ListSpring(response: motion.snap.duration, dampingFraction: 1 - motion.snap.bounce)))
        #expect(WorkspacesMetalController.smoothPart
            == .spring(ListSpring(response: motion.smooth.duration, dampingFraction: 1 - motion.smooth.bounce)))
    }

    @Test func aMacsStatusChangeAnimatesTheMarkAsTheCellDoes() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let row = WorkspacesListModel.rowID("w1")
        host.controller.update(model: model(version: 2, status: .done), actions: host.actions, animated: false,
                               membershipKey: 0)
        turn()
        _ = host.list.engine.frame(at: CACurrentMediaTime())
        #expect(host.list.engine.hasMotion, "the mark animates, as the cell's .animation(snap, value: status)")
        let ran = settle(host.list)
        #expect(ran > 0.1 && ran < 1, "on snap's curve: \(ran) s")

        // The same values published again (a live burst): nothing starts again.
        host.controller.update(model: model(version: 3, status: .done), actions: host.actions, animated: false,
                               membershipKey: 0)
        turn()
        _ = host.list.engine.frame(at: CACurrentMediaTime())
        #expect(!host.list.engine.hasMotion, "an unchanged status animates nothing")

        // Reduce Motion: at once.
        host.list.engine.motion.reduced = true
        host.controller.update(model: model(version: 4, status: .needsYou), actions: host.actions, animated: false,
                               membershipKey: 0)
        turn()
        _ = host.list.engine.frame(at: CACurrentMediaTime())
        #expect(!host.list.engine.hasMotion, "Reduce Motion: the mark changes at once")
        #expect(host.list.engine.drawnRows.contains { $0.id == row })
    }

    @Test func aMacsPinChangeAnimatesThePinIconAndTitle() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        host.controller.update(model: model(version: 2, pinned: true), actions: host.actions, animated: false,
                               membershipKey: 0)
        turn()
        _ = host.list.engine.frame(at: CACurrentMediaTime())
        #expect(host.list.engine.hasMotion, "the pin fades in from 0.6 and the title slides, as .animation(smooth, value:)")
        let ran = settle(host.list)
        #expect(ran > 0.1 && ran < 1, "on smooth's curve: \(ran) s")

        host.list.engine.motion.reduced = true
        host.controller.update(model: model(version: 3, pinned: false), actions: host.actions, animated: false,
                               membershipKey: 0)
        turn()
        _ = host.list.engine.frame(at: CACurrentMediaTime())
        #expect(!host.list.engine.hasMotion, "Reduce Motion: the pin goes at once")
    }

    @Test func eachValueMovesOnlyItsOwnParts() {
        func row(status: WorkspaceStatus = .idle, pinned: Bool = false, stale: Bool = false, archived: Bool = false)
            -> WorkspacesMetalRow {
            WorkspacesMetalRow(title: "a", icon: nil, pinnedInGroup: pinned, mark: .none, time: nil, timeStrong: false,
                               lineLead: nil, lineRest: nil, lineShimmers: false, titleInk: .label,
                               glyphOpacity: archived ? WorkspaceRow.archivedOpacity : 1, lineOpacity: 1, isStale: stale,
                               compact: false, status: status)
        }
        let snap = WorkspacesMetalController.snapPart
        let smooth = WorkspacesMetalController.smoothPart
        #expect(WorkspacesMetalController.rowMotion(row(), row(status: .done)) == ["mark": snap])
        #expect(WorkspacesMetalController.rowMotion(row(), row(pinned: true))
            == ["pin": smooth, "icon": smooth, .text("title"): smooth])
        let whole = Dictionary(uniqueKeysWithValues: WorkspacesMetalController.rowParts.map { ($0, smooth) })
        #expect(WorkspacesMetalController.rowMotion(row(), row(stale: true)) == whole)
        #expect(WorkspacesMetalController.rowMotion(row(), row(archived: true)) == whole)
        // Archived and a new status together: the mark on its own (inner) curve, the rest on the row's.
        var both = whole
        both["mark"] = snap
        #expect(WorkspacesMetalController.rowMotion(row(), row(status: .done, archived: true)) == both)
        #expect(WorkspacesMetalController.rowMotion(row(), row()).isEmpty)

        let open = WorkspacesMetalGroup(name: "g", colorHex: nil, count: 2, isCollapsed: false, isArchived: false)
        var folded = open
        folded.isCollapsed = true
        #expect(WorkspacesMetalController.headerMotion(open, folded) == ["chevron": smooth])
    }
}
#endif

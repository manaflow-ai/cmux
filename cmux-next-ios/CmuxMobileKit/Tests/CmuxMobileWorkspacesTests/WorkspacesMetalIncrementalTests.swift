#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list follows a patched model (the owner's `patchedFrom`/`patchedItems`, as the UICollectionView list
/// does) row by row: a busy agent's new title in a long list converts, measures and draws that row alone, never the
/// whole list (at 5000 rows a whole rebuild per update cost 23 to 36 ms p95 where the old list took 8 to 10).
@MainActor
@Suite(.serialized) struct WorkspacesMetalIncrementalTests {
    struct Host {
        let window: UIWindow
        let controller: WorkspacesMetalController
        let actions: WorkspacesCollectionActions
    }

    private func host() -> Host {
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
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return Host(window: window, controller: controller, actions: actions)
    }

    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    /// Turns until the list has drawn the frame it owes: the mount's first frame at the list's size, which lays out the
    /// rows on screen. The list gets its size in the layout after the update, and a single 20 ms turn could end before
    /// the frame that follows: the renamed row's update then drew that frame and laid out all 28 rows on screen (the
    /// kit run at f56475fc, argument 2), where the update itself laid out one.
    private func settle(_ host: Host) {
        let deadline = Date().addingTimeInterval(1)
        repeat { turn() } while host.controller.list?.surface.wantsFrame == true && Date() < deadline
    }

    /// What one update cost the presenter and the engine.
    struct Cost: Equatable {
        var converted = 0, updated = 0, estimated = 0, laidOut = 0, applied = 0
    }

    private func cost(_ host: Host, _ body: () -> Void) -> Cost {
        let engine = { host.controller.list!.engine.counters }
        let before = engine(), converted = host.controller.snapshots.rowsConverted
        body()
        let after = engine()
        return Cost(converted: host.controller.snapshots.rowsConverted - converted,
                    updated: after.rowsUpdated - before.rowsUpdated,
                    estimated: after.heightsEstimated - before.heightsEstimated,
                    laidOut: after.rowsLaidOut - before.rowsLaidOut,
                    applied: after.snapshotsApplied - before.snapshotsApplied)
    }

    private static func patched(_ count: Int, renaming index: Int, version: Int) -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(count, titles: [index: "renamed \(index)"], version: version)
        model.patchedFrom = version - 1
        model.patchedItems = [WorkspacesListModel.rowID("w\(index)")]
        return model
    }

    /// Row 2 is on screen; row 900 is far below it, held `pending` (`WorkspacesMetalNearRowsTests`): its new title
    /// converts nothing until it comes near.
    @Test(arguments: [2, 900])
    func aSingleTitleUpdateTouchesOneRow(_ index: Int) throws {
        let host = host()
        defer { host.window.isHidden = true }
        let first = cost(host) {
            host.controller.update(model: WorkspacesApplyPerFrameTests.model(1000, version: 1), actions: host.actions,
                                   animated: false, membershipKey: 0)
            settle(host)
        }
        #expect(first.converted + host.controller.snapshots.pending.count == 1000)
        #expect(first.converted < 200, "rows converted at the mount: \(first.converted)")
        let offScreen = index >= first.converted
        let key = WorkspacesListModel.rowID("w\(index)")
        let shown = { host.controller.list?.engine.snapshot.sections.flatMap(\.rows).first { $0.id == key }?.contentHash }
        let was = try #require(shown())
        let one = cost(host) {
            host.controller.update(model: Self.patched(1000, renaming: index, version: 2), actions: host.actions,
                                   animated: false, membershipKey: 0)
            turn()
        }
        #expect(one.converted == (offScreen ? 0 : 1), "rows converted: \(one.converted)")
        #expect(one.updated == (offScreen ? 0 : 1))
        #expect(one.estimated == 0, "heights estimated: \(one.estimated)")
        #expect(one.laidOut <= 1, "rows laid out: \(one.laidOut)")
        #expect(one.applied == 0, "a whole snapshot was applied")
        if offScreen {
            // Brought on screen, it draws the new title.
            #expect(host.controller.list?.engine.scrollToRow(key, position: .top, animated: false) == true)
            host.controller.realizeNearRows()
            let content = try #require(host.controller.list?.engine.snapshot.sections.flatMap(\.rows).first { $0.id == key }?
                .content(as: WorkspacesMetalContent.self))
            guard case let .row(row) = content.body else { Issue.record("row 900 is still pending"); return }
            #expect(row.title == "renamed \(index)")
        } else {
            #expect(shown() != was, "the renamed row's content did not reach the engine")
        }
    }

    /// A model that is not patched from the one shown is compared whole, and still only its changed row measures.
    @Test func aWholeModelWithOneNewTitleMeasuresOneRow() {
        let host = host()
        defer { host.window.isHidden = true }
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(1000, version: 1), actions: host.actions,
                               animated: false, membershipKey: 0)
        turn()
        let whole = cost(host) {
            host.controller.update(model: WorkspacesApplyPerFrameTests.model(1000, titles: [7: "renamed"], version: 5),
                                   actions: host.actions, animated: false, membershipKey: 0)
            turn()
        }
        #expect(whole.converted == 1)
        #expect(whole.estimated <= 1)
        #expect(whole.applied == 1)
    }

    /// A row more at the top, in a model the owner built reusing the shown rows (`WorkspacesListRowReuse`): its
    /// sections differ, and it names the one item it changed. That row alone converts; nothing is compared or measured
    /// again (each of 5000 rows compared cost 3.8 ms of an insert at n5000).
    @Test func aRowComingInAReusedModelConvertsThatRowAlone() {
        let host = host()
        defer { host.window.isHidden = true }
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(1000, version: 1), actions: host.actions,
                               animated: false, membershipKey: 0)
        turn()
        var model = WorkspacesApplyPerFrameTests.model(1000, version: 2)
        let key = WorkspacesListModel.rowID("w5000")
        model.sections[0].items.insert(key, at: 0)
        model.items[key] = WorkspacesApplyPerFrameTests.row(5000)
        model.patchedFrom = 1
        model.patchedItems = [key]
        model.patchedMoves = [WorkspacesListRowReuse.structural]
        let one = cost(host) {
            host.controller.update(model: model, actions: host.actions, animated: false, membershipKey: 0)
            turn()
        }
        #expect(one.converted == 1, "rows converted: \(one.converted)")
        #expect(one.estimated <= 1, "heights estimated: \(one.estimated)")
        #expect(one.applied == 1)
        #expect(host.controller.list?.engine.snapshot.sections.first?.rows.first?.id == key)
    }

    /// A row renamed in place (a patched model), then a row coming at the top: the snapshot takes the rows it drew last
    /// time where they still are, but never the renamed row's old drawing.
    @Test func aRowPatchedInPlaceKeepsItsNewContentWhenRowsCome() throws {
        let host = host()
        defer { host.window.isHidden = true }
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(1000, version: 1), actions: host.actions,
                               animated: false, membershipKey: 0)
        turn()
        host.controller.update(model: Self.patched(1000, renaming: 5, version: 2), actions: host.actions,
                               animated: false, membershipKey: 0)
        turn()
        let key5 = WorkspacesListModel.rowID("w5")
        let shown = { (id: String) in host.controller.list?.engine.snapshot.sections.flatMap(\.rows).first { $0.id == id }?.contentHash }
        let renamed = try #require(shown(key5))
        var model = WorkspacesApplyPerFrameTests.model(1000, titles: [5: "renamed 5"], version: 3)
        let key = WorkspacesListModel.rowID("w5000")
        model.sections[0].items.insert(key, at: 0)
        model.items[key] = WorkspacesApplyPerFrameTests.row(5000)
        model.patchedFrom = 2
        model.patchedItems = [key]
        model.patchedMoves = [WorkspacesListRowReuse.structural]
        let one = cost(host) {
            host.controller.update(model: model, actions: host.actions, animated: false, membershipKey: 0)
            turn()
        }
        #expect(one.converted == 1, "rows converted: \(one.converted)")
        #expect(shown(key5) == renamed, "the renamed row went back to its old drawing")
        #expect(host.controller.list?.engine.snapshot.sections.first?.rows.count == 1001)
    }

    /// A group header's into band is the UICollectionView list's (#87103's geometry, `WorkspaceDropGapNaming`):
    /// 25% to 75%, held to 10% and 90% once the drop is into it.
    @Test func aHeadersIntoBandIsTheOldListsBand() {
        let held = WorkspaceDropGapNaming.intoBand(holding: true)
        let fresh = WorkspaceDropGapNaming.intoBand(holding: false)
        #expect(ListDragMath.region(fraction: 0.15, acceptsInto: true, band: held) == .into)
        #expect(ListDragMath.region(fraction: 0.15, acceptsInto: true, band: fresh) == .before)
        #expect(ListDragMath.region(fraction: 0.85, acceptsInto: true, band: held) == .into)
        #expect(ListDragMath.region(fraction: 0.85, acceptsInto: true, band: fresh) == .after)
    }
}
#endif

#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A busy Mac's changes reach the Workspaces list as many model updates in one turn of the main
/// run loop. The list applies them once per turn, redraws only the rows whose value changed, and
/// for a model updated from the shown one compares only its changed items, not every section and
/// row (WS-9). A change that removes rows above the one being read keeps that row in place.
@MainActor
@Suite(.serialized) struct WorkspacesApplyPerFrameTests {
    struct Host {
        let window: UIWindow
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
    }

    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func row(_ index: Int, title: String? = nil) -> WorkspacesListItem {
        let ws = Workspace(id: "w\(index)", macID: "mac-1", title: title ?? "agent \(index)", directory: "~/p\(index)",
                           branch: "main", tabs: [], lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    static func model(_ count: Int, titles: [Int: String] = [:], version: Int = 0) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = (0..<count).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for index in 0..<count { model.items[ids[index]] = row(index, title: titles[index]) }
        model.version = version
        return model
    }

    private func host() -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
        let view = list.makeView()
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

    /// Lets the main run loop turn (the list applies at the end of the turn its updates came in).
    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    @Test func manyUpdatesInOneTurnAreOneApplyRedrawingTheChangedRowsAlone() {
        let host = host()
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model(200), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        let passes = host.list.applyPasses, snapshots = host.list.applyCount, redrawn = host.list.reconfigureCount
        // 30 publications in one turn, touching rows 1, 2 and 3 over and over.
        var titles: [Int: String] = [:]
        for round in 0..<30 {
            titles[1 + round % 3] = "agent \(1 + round % 3) r\(round)"
            host.list.update(model: Self.model(200, titles: titles), actions: host.actions, animated: false, membershipKey: 0)
        }
        turn()
        #expect(host.list.applyPasses == passes + 1, "\(host.list.applyPasses - passes) applies for one turn's updates")
        #expect(host.list.applyCount == snapshots, "a content change applied a snapshot")
        #expect(Set(host.list.lastReconfigured) == ["ws.w1", "ws.w2", "ws.w3"], "redrew \(host.list.lastReconfigured)")
        #expect(host.list.reconfigureCount - redrawn == 3)
    }

    /// Models updated from the shown one (the list's patch path): the changed items alone are
    /// compared and redrawn, chained over several updates in one turn.
    @Test func patchedModelsApplyTheirChangedItemsAlone() {
        let host = host()
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model(200, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        let patched = host.list.patchedApplyCount
        var second = Self.model(200, titles: [4: "four"], version: 2)
        second.patchedFrom = 1
        second.patchedItems = ["ws.w4"]
        var third = Self.model(200, titles: [4: "four", 6: "six"], version: 3)
        third.patchedFrom = 2
        third.patchedItems = ["ws.w6"]
        host.list.update(model: second, actions: host.actions, animated: false, membershipKey: 0)
        host.list.update(model: third, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.patchedApplyCount == patched + 1)
        #expect(Set(host.list.lastReconfigured) == ["ws.w4", "ws.w6"])
        // A model not built from the shown one compares the whole list again.
        host.list.update(model: Self.model(200, titles: [4: "four", 6: "six", 8: "eight"], version: 9),
                         actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.patchedApplyCount == patched + 1)
        #expect(host.list.lastReconfigured == ["ws.w8"])
    }

    /// An active workspace jumps to the top on every tick (the normal live case): a model patched
    /// with that one move applies one move, not a new snapshot of every row.
    @Test func aRowMovedToTheTopIsOneMove() {
        let host = host()
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model(300, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        let moves = host.list.movedApplyCount
        var next = Self.model(300, titles: [150: "jumped"], version: 2)
        var order = next.sections[0].items
        let key = WorkspacesListModel.rowID("w150")
        order.removeAll { $0 == key }
        order.insert(key, at: 0)
        next.sections[0].items = order
        next.patchedFrom = 1
        next.patchedItems = [key]
        next.patchedMoves = [key]
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.movedApplyCount == moves + 1, "the move rebuilt the list")
        #expect(host.list.shownItemIDs(inSection: "recent") == order, "the list's order is the model's")
        #expect(host.list.lastReconfigured == [key])
    }

    /// A busy row jumps to the top on every tick while the person scrolls: no move is applied
    /// during the scroll (the rows update in place), then one apply at rest leaves the list in
    /// the order a live apply would have shown, the row being read in place.
    @Test func reordersWhileScrollingWaitForRestThenApplyOnce() throws {
        let host = host()
        defer {
            host.window.isHidden = true
            ListApplyProbe.shared.codeDrivenScroll = false
        }
        host.list.update(model: Self.model(300, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        host.view.contentOffset.y = 3000
        host.view.layoutIfNeeded()
        ListApplyProbe.shared.codeDrivenScroll = true
        let moves = host.list.movedApplyCount, snapshots = host.list.applyCount
        var order = Self.model(300).sections[0].items
        var titles: [Int: String] = [:]
        var version = 1
        for tick in 0..<12 {
            // The scroll moves on (a frame of the rig's scroll), then a tick's row jumps up.
            host.view.contentOffset.y += 6
            let row = 40 + tick * 17
            let key = WorkspacesListModel.rowID("w\(row)")
            titles[row] = "busy \(tick)"
            order.removeAll { $0 == key }
            order.insert(key, at: 0)
            var next = Self.model(300, titles: titles, version: version + 1)
            next.sections[0].items = order
            next.patchedFrom = version
            next.patchedItems = [key]
            next.patchedMoves = [key]
            version += 1
            host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
            turn()
        }
        #expect(host.list.movedApplyCount == moves, "a move applied while scrolling")
        #expect(host.list.applyCount == snapshots)
        #expect(host.list.deferredReorderCount >= 12)
        #expect(host.list.shownItemIDs(inSection: "recent") == Self.model(300).sections[0].items,
                "the shown order changed during the scroll")
        // The row kept in place: the first one being read that the ticks did not move.
        let moved = Set((0..<12).map { WorkspacesListModel.rowID("w\(40 + $0 * 17)") })
        let anchor = try #require(host.list.readingAnchor()?.ids.first { !moved.contains($0.id) })
        // The scroll rests: the moving window passes with no new offset.
        RunLoop.current.run(until: Date().addingTimeInterval(WorkspacesListController.movingWindow + 0.2))
        host.view.layoutIfNeeded()
        #expect(host.list.restedApplyCount == 1, "one apply at rest")
        #expect(host.list.applyCount == snapshots + 1)
        #expect(host.list.shownItemIDs(inSection: "recent") == order, "the order a live apply shows")
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id })
        #expect(abs(after.delta - anchor.delta) <= 0.5, "the row being read moved \(after.delta - anchor.delta) pt at rest")
    }

    /// A finger's scroll ends in UIKit's end-of-drag callback, which runs while `isDragging` still
    /// reads true: the held order applies there (edgeui-5: held=1 rested=0 under a real finger).
    @Test func theHeldOrderAppliesWhenTheDragEnds() {
        let host = host()
        defer {
            host.window.isHidden = true
            ListApplyProbe.shared.codeDrivenScroll = false
        }
        host.list.update(model: Self.model(100, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.contentOffset.y = 1500
        ListApplyProbe.shared.codeDrivenScroll = true
        host.view.contentOffset.y += 6
        var next = Self.model(100, titles: [60: "busy"], version: 2)
        let key = WorkspacesListModel.rowID("w60")
        next.sections[0].items.removeAll { $0 == key }
        next.sections[0].items.insert(key, at: 0)
        next.patchedFrom = 1
        next.patchedItems = [key]
        next.patchedMoves = [key]
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.deferredReorderCount == 1)
        // The finger lifts with no fling: UIKit says so while the list still reads as scrolling.
        host.list.scrollViewDidEndDragging(host.view, willDecelerate: false)
        #expect(host.list.restedApplyCount == 1)
        // The rest apply runs while UIKit still reports the drag: it is not a move under the finger.
        #expect(host.list.movedWhileScrollingCount == 0)
        #expect(host.list.shownItemIDs(inSection: "recent") == next.sections[0].items)
    }

    /// `base` updated with one live change: row `row` gets activity and moves to `index` of its
    /// section (the inbox's patched model, with that one move).
    static func patched(_ base: WorkspacesListModel, moving row: Int, to index: Int, version: Int) -> WorkspacesListModel {
        var next = base
        let key = WorkspacesListModel.rowID("w\(row)")
        next.items[key] = Self.row(row, title: "busy \(version)")
        next.sections[0].items.removeAll { $0 == key }
        next.sections[0].items.insert(key, at: index)
        next.version = version
        next.patchedFrom = base.version
        next.patchedItems = [key]
        next.patchedMoves = [key]
        return next
    }

    /// Where item `id` starts on screen (relative to the scroll offset).
    private func screenY(_ host: Host, _ id: String) -> CGFloat? {
        guard let index = host.list.shownItemIDs(inSection: "recent").firstIndex(of: id),
              let frame = host.view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return nil }
        return frame.minY - host.view.contentOffset.y
    }

    /// Shows every row from the top down to `y` once, so each has its measured height and not the
    /// list layout's estimate. Otherwise the offset checks below measure the estimate: a row that
    /// moves from a measured place to an unmeasured one changes the content height above the
    /// screen, and the offset follows it while nothing on screen moves (step 2192cf41: 9.33 pt, with
    /// the row below the moved one in place).
    private func measureRows(_ host: Host, through y: CGFloat) {
        var offset: CGFloat = 0
        while offset < y {
            host.view.contentOffset.y = offset
            host.view.layoutIfNeeded()
            offset += host.view.bounds.height / 2
        }
    }

    /// Scrolls near `y`, then so the first row whose top shows starts exactly at the visible top
    /// (under the bars): that row's place in the section and its height.
    private func alignRowToTop(_ host: Host, near y: CGFloat) throws -> (index: Int, height: CGFloat) {
        host.view.contentOffset.y = y
        host.view.layoutIfNeeded()
        var index = 0
        for _ in 0..<3 {
            let top = host.view.contentOffset.y + host.view.adjustedContentInset.top
            let path = try #require(host.view.indexPathsForVisibleItems.sorted().first { path in
                (host.view.layoutAttributesForItem(at: path)?.frame.minY ?? -.infinity) >= top - 0.5
            })
            index = path.item
            let frame = try #require(host.view.layoutAttributesForItem(at: path)?.frame)
            host.view.contentOffset.y = frame.minY - host.view.adjustedContentInset.top
            host.view.layoutIfNeeded()
        }
        let frame = try #require(host.view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame)
        return (index, frame.height)
    }

    /// A finger's coast holds a reorder, then a tap stops the coast: UIKit calls neither
    /// `scrollViewDidEndDecelerating` nor `didEndDragging`. The held order still applies once the
    /// list rests, in every build (#47342 review, finding 1; the Feed's `restTimer`).
    @Test func aHeldOrderAppliesWhenACoastStopsWithNoEndCallback() {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(100, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.contentOffset.y = 1500
        host.view.layoutIfNeeded()
        var moving = true
        host.list.fingerMoves = { _ in moving }
        let next = Self.patched(base, moving: 60, to: 0, version: 2)
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.deferredReorderCount == 1)
        #expect(host.list.shownItemIDs(inSection: "recent") == base.sections[0].items, "the reorder applied under the finger")
        moving = false
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        #expect(host.list.restedApplyCount == 1, "the held order never applied at rest")
        #expect(host.list.shownItemIDs(inSection: "recent") == next.sections[0].items)
    }

    /// A reorder held for a scroll, then, at rest, a live change that moves another row: the list
    /// shows the model's whole order. Applying that change's own move alone left the held row
    /// where it was while the list believed it at the top (#47342 review, finding 1).
    @Test func aMoveAtRestAfterAHeldOrderShowsTheModelsWholeOrder() {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(100, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.contentOffset.y = 1500
        host.view.layoutIfNeeded()
        var moving = true
        host.list.fingerMoves = { _ in moving }
        let held = Self.patched(base, moving: 80, to: 0, version: 2)
        host.list.update(model: held, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        #expect(host.list.deferredReorderCount == 1)
        moving = false
        let next = Self.patched(held, moving: 20, to: 0, version: 3)
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        let shown = host.list.shownItemIDs(inSection: "recent")
        #expect(shown == next.sections[0].items, "shown \(Array(shown.prefix(3))), the model \(Array(next.sections[0].items.prefix(3)))")
    }

    /// At rest below the top, the row being read gets activity and moves to the top: the rows
    /// around it stay where they are on screen. The list never follows the moved row to the top
    /// (#47342 review, finding 2; the Feed's travelling rows).
    @Test func theRowBeingReadMovingToTheTopLeavesTheOthersInPlace() throws {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(300, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        measureRows(host, through: 3000)
        let read = try alignRowToTop(host, near: 3000)
        let below = WorkspacesListModel.rowID("w\(read.index + 1)")
        let belowY = try #require(screenY(host, below))
        let offset = host.view.contentOffset.y
        host.list.update(model: Self.patched(base, moving: read.index, to: 0, version: 2), actions: host.actions,
                         animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        #expect(host.list.shownItemIDs(inSection: "recent").first == WorkspacesListModel.rowID("w\(read.index)"))
        #expect(abs(host.view.contentOffset.y - offset) <= 0.5,
                "the list followed the moved row: offset \(offset) -> \(host.view.contentOffset.y)")
        let after = try #require(screenY(host, below))
        #expect(abs(after - belowY) <= 0.5, "the row below the moved one moved \(after - belowY) pt")
    }

    /// A row only peeking under the bar (its last 8 pt show) is not the row being read: a row the
    /// Mac moves in between it and the row below leaves the row below in place, not the sliver.
    @Test func aRowPeekingUnderTheBarIsNotTheRowBeingRead() throws {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(300, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        let peeking = try alignRowToTop(host, near: 3000)
        host.view.contentOffset.y += peeking.height - 8
        host.view.layoutIfNeeded()
        let read = WorkspacesListModel.rowID("w\(peeking.index + 1)")
        let readY = try #require(screenY(host, read))
        host.list.update(model: Self.patched(base, moving: 250, to: peeking.index + 1, version: 2), actions: host.actions,
                         animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        let shown = host.list.shownItemIDs(inSection: "recent")
        #expect(shown[peeking.index + 1] == WorkspacesListModel.rowID("w250"))
        let after = try #require(screenY(host, read))
        #expect(abs(after - readY) <= 0.5, "the row being read moved \(after - readY) pt (kept the row peeking under the bar)")
    }

    /// Rows coming or going, and a row into Needs You, apply at once even mid-scroll.
    @Test func membershipChangesApplyAtOnceWhileScrolling() {
        let host = host()
        defer {
            host.window.isHidden = true
            ListApplyProbe.shared.codeDrivenScroll = false
        }
        host.list.update(model: Self.model(100), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.contentOffset.y = 1500
        ListApplyProbe.shared.codeDrivenScroll = true
        host.view.contentOffset.y += 6
        var needs = Self.model(100)
        let key = WorkspacesListModel.rowID("w50")
        needs.sections[0].items.removeAll { $0 == key }
        needs.sections.insert(ListSectionIDs(id: "needs", items: [key]), at: 0)
        host.list.update(model: needs, actions: host.actions, animated: false, membershipKey: 1)
        turn()
        #expect(host.list.shownItemIDs(inSection: "needs") == [key], "Needs You waited for the scroll")
        #expect(host.list.deferredReorderCount == 0)
    }

    /// The list model's move edit puts each moved row at its place in the inbox's new order
    /// (random jumps, several at once, with and without a title row).
    @Test func theModelsMoveEditMatchesTheNewOrder() {
        var random = WorkspaceInboxPatchTests.Generator(state: 11)
        for round in 0..<300 {
            let count = 2 + random.next(40)
            var list = (0..<count).map { Workspace(id: "w\($0)", macID: "m", title: "", directory: "", tabs: [], lastActivityAt: Self.now) }
            let titled = round % 2 == 0
            var section = ListSectionIDs(id: "recent", items: (titled ? ["title.recent"] : []) + list.map { WorkspacesListModel.rowID($0.id) })
            var rows: Set<String> = []
            for _ in 0..<(1 + random.next(3)) {
                let from = random.next(list.count)
                let ws = list.remove(at: from)
                list.insert(ws, at: random.next(list.count + 1))
                rows.insert(ws.id)
            }
            var moved: Set<String> = []
            #expect(WorkspacesList.move(rows: rows, in: &section, to: list, moved: &moved))
            let expected = (titled ? ["title.recent"] : []) + list.map { WorkspacesListModel.rowID($0.id) }
            #expect(section.items == expected, "round \(round)")
            if section.items != expected { return }
        }
    }

    /// Mid-list, rows above the one being read leave without animation (a busy Mac closed them):
    /// the row being read stays where it was on screen.
    @Test func rowsRemovedAboveTheRowBeingReadLeaveItInPlace() throws {
        let host = host()
        defer { host.window.isHidden = true }
        host.list.update(model: Self.model(200), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        host.view.contentOffset.y = 2000
        host.view.layoutIfNeeded()
        let anchor = try #require(host.list.readingAnchor()?.ids.first)
        var fewer = Self.model(200)
        fewer.sections[0].items.removeFirst(5)
        host.list.update(model: fewer, actions: host.actions, animated: false, membershipKey: 1)
        turn()
        host.view.layoutIfNeeded()
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id })
        #expect(abs(after.delta - anchor.delta) <= 0.5, "the row being read moved \(after.delta - anchor.delta) pt")
    }

    /// At rest below the top, rows arrive above the one being read (gap audit A, SH-11): a new
    /// workspace from the Mac at the top of Recent, or a row from below the screen into a Needs You
    /// section over Recent. The row being read stays where it was on screen.
    @Test(arguments: [Arrival.newWorkspace, .needsYou])
    func rowsArrivingAboveTheRowBeingReadAtRestLeaveItInPlace(_ arrival: Arrival) throws {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(200, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        measureRows(host, through: 2600)
        host.view.contentOffset.y = 2000
        host.view.layoutIfNeeded()
        #expect(!host.list.isScrolling(now: CACurrentMediaTime()), "the list is not at rest")
        let anchor = try #require(host.list.readingAnchor()?.ids.first)
        host.list.update(model: arrival.model(from: base), actions: host.actions, animated: false, membershipKey: 1)
        turn()
        host.view.layoutIfNeeded()
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id })
        #expect(abs(after.delta - anchor.delta) <= 0.5, "the row being read moved \(after.delta - anchor.delta) pt (\(arrival))")
    }

    /// At rest below the top, a row arriving below the one being read changes nothing above it:
    /// the change still animates in, and the row being read stays where it was.
    @Test func aRowArrivingBelowTheRowBeingReadAtRestStillAnimates() throws {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(200, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        measureRows(host, through: 2600)
        host.view.contentOffset.y = 2000
        host.view.layoutIfNeeded()
        let anchor = try #require(host.list.readingAnchor()?.ids.first)
        let animated = host.list.animatedApplyCount
        var next = base
        let key = WorkspacesListModel.rowID("w999")
        next.items[key] = Self.row(999, title: "new")
        next.sections[0].items.append(key)
        next.version = 2
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 1)
        turn()
        host.view.layoutIfNeeded()
        #expect(host.list.animatedApplyCount == animated + 1, "a change below the reader stopped animating")
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id })
        #expect(abs(after.delta - anchor.delta) <= 0.5, "the row being read moved \(after.delta - anchor.delta) pt")
    }

    /// What counts as a change above the row being read: rows or sections coming, going or moving
    /// before it. Rows after it, and the row being read going itself, do not.
    @Test func whatCountsAsAChangeAboveTheRowBeingRead() {
        typealias Controller = WorkspacesListController
        let anchor = Controller.ReadingAnchor(ids: [("c", 0), ("d", 40), ("e", 80)])
        let old = [ListSectionIDs(id: "recent", items: ["a", "b", "c", "d", "e", "f"])]
        func above(_ items: [String], sections extra: [ListSectionIDs] = []) -> Bool {
            Controller.changesAbove(anchor, old: old, new: extra + [ListSectionIDs(id: "recent", items: items)])
        }
        #expect(above(["n", "a", "b", "c", "d", "e", "f"]), "a row inserted at the top")
        #expect(above(["a", "c", "d", "e", "f"]), "a row removed above")
        #expect(above(["b", "a", "c", "d", "e", "f"]), "rows above swapped")
        #expect(above(["a", "c", "d", "e", "f"], sections: [ListSectionIDs(id: "needs", items: ["b"])]), "a row into Needs You")
        #expect(above(["a", "b", "c", "d", "e", "f"], sections: [ListSectionIDs(id: "needs", items: [])]), "a new section above")
        #expect(!above(["a", "b", "c", "d", "e", "f", "n"]), "a row added at the end")
        #expect(!above(["a", "b", "c", "e", "d", "f"]), "rows below the reader swapped")
        #expect(!above(["a", "b", "d", "e", "f"]), "the row being read itself removed")
        #expect(above(["n", "a", "b", "d", "e", "f"]), "the row being read removed and a row added above")
        #expect(above(["x", "y"]), "nothing on screen stays")
    }

    /// The person's own change above the row being read (a pin from a row's menu, in an animated
    /// transaction) still animates: only the Mac's changes are held to the reader.
    @Test func thePersonsOwnChangeAboveTheRowBeingReadStillAnimates() throws {
        let host = host()
        defer { host.window.isHidden = true }
        let base = Self.model(200, version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        measureRows(host, through: 2600)
        host.view.contentOffset.y = 2000
        host.view.layoutIfNeeded()
        let animated = host.list.animatedApplyCount, held = host.list.heldReaderCount
        var pinned = base
        let key = WorkspacesListModel.rowID("w190")
        pinned.sections[0].items.removeAll { $0 == key }
        pinned.sections.insert(ListSectionIDs(id: "pinned", items: [key]), at: 0)
        pinned.version = 2
        host.list.update(model: pinned, actions: host.actions, animated: true, membershipKey: 0)
        turn()
        #expect(host.list.animatedApplyCount == animated + 1, "the person's pin stopped animating")
        #expect(host.list.heldReaderCount == held)
    }

    enum Arrival: String, CustomStringConvertible, CaseIterable {
        case newWorkspace, needsYou
        var description: String { rawValue }

        /// `base` with the arrival: a new workspace at the top of Recent, or row 190 (below the
        /// screen) into a Needs You section over Recent.
        @MainActor func model(from base: WorkspacesListModel) -> WorkspacesListModel {
            var next = base
            switch self {
            case .newWorkspace:
                let key = WorkspacesListModel.rowID("w999")
                next.items[key] = WorkspacesApplyPerFrameTests.row(999, title: "new")
                next.sections[0].items.insert(key, at: 0)
            case .needsYou:
                let key = WorkspacesListModel.rowID("w190")
                next.sections[0].items.removeAll { $0 == key }
                next.sections.insert(ListSectionIDs(id: "needs", items: [key]), at: 0)
            }
            next.version = base.version + 1
            return next
        }
    }
}
#endif

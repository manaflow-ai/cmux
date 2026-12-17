#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The I40 P1b prototype (`WorkspacesLiveStructure`, DEV switch `workspaces.liveStructure`), against
/// Aziz's rules of 2026-12-04: "all reorderings and crud operations in the list need to be animated,
/// changes in place for a workspace row though don't need animations ... the viewport must not change
/// just because a row was changed outside the viewport ... we must not show stale data at any point."
///
/// The question (A) these answer: can an animated structure apply keep the rows on screen exactly in
/// place in the same pass, at rest, under a moving finger and while the list coasts? Each run plays
/// a stream of moves, inserts and deletes above the rows on screen at 545 workspaces, one apply per
/// tick, and reads every frame where each row on screen is drawn (presentation layers: what the
/// render shows mid-animation). The finger and the coast move the list's offset every frame, as a
/// pan and a deceleration do. A row that did not change must sit where it was minus what the finger
/// scrolled ("viewport drift"); the list must show the latest order one frame after each change
/// ("stale frames"); every structure change must animate ("unanimated structure changes").
/// Each run prints a `P1B-LIVE` line with its numbers.
@MainActor
@Suite(.serialized) struct WorkspacesLiveStructureTests {
    struct Host {
        let window: UIWindow
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
    }

    enum Scene: String, CaseIterable, CustomStringConvertible {
        /// The list at rest.
        case atRest
        /// A finger drags the list slowly (1.5 pt a frame).
        case underFinger
        /// The list coasts after a fling (12 pt a frame, slowing by 3 % a frame).
        case coasting
        var description: String { rawValue }
    }

    struct Measure: CustomStringConvertible {
        var frames = 0
        var samples = 0
        var maxDrift: CGFloat = 0
        var driftSum: CGFloat = 0
        var staleFrames = 0
        var changes = 0
        /// The worst sample: where and when it was, and whether its cell was new that frame.
        var worst = ""
        /// The first sample off by more than half a point: what the layout and the cell's model said
        /// then (the worst one can be a later frame of the same fault).
        var first = ""
        /// Samples of a row drawn off screen where it should also be off screen (a cell UIKit keeps
        /// while it animates away): nothing the person sees, so not drift.
        var offScreen = 0
        /// What the finger or the coast asked the list to scroll, and what it scrolled: the list
        /// keeps its offset on whole pixels, so a step a fraction of a pixel long moves it a whole
        /// pixel or none.
        var asked: CGFloat = 0
        var scrolled: CGFloat = 0
        /// Frames in which the list's own bounds animated (an offset change drawn over time): the
        /// rows on screen then stay in place only while the cells' animations keep step with it.
        var boundsAnimated = 0
        var description: String {
            String(format: "frames=%ld samples=%ld maxDrift=%.2f meanDrift=%.3f stale=%ld changes=%ld offScreen=%ld scrolled=%.2f asked=%.2f boundsAnimated=%ld",
                   frames, samples, Double(maxDrift), samples == 0 ? 0 : Double(driftSum) / Double(samples), staleFrames, changes, offScreen,
                   Double(scrolled), Double(asked), boundsAnimated)
                + (worst.isEmpty ? "" : " worst=[\(worst)]") + (first.isEmpty ? "" : " first=[\(first)]")
        }
    }

    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let count = 545

    static func row(_ id: String) -> WorkspacesListItem {
        let ws = Workspace(id: id, macID: "mac-1", title: "agent \(id)", directory: "", branch: nil, tabs: [], lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false,
                                      canManage: true, canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    static func model(_ ids: [String], version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        model.sections = [ListSectionIDs(id: "recent", items: ids.map(WorkspacesListModel.rowID))]
        for id in ids { model.items[WorkspacesListModel.rowID(id)] = row(id) }
        model.version = version
        return model
    }

    private func host(live: Bool, compensation: WorkspacesListController.LiveCompensation) -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
        list.liveStructureOverride = live
        list.liveCompensation = compensation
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

    /// Where the workspace `id`'s row is drawn on screen this frame.
    static func top(_ host: Host, _ id: String) -> CGFloat? {
        host.list.drawnTop(of: WorkspacesListModel.rowID(id))
    }

    /// Whether the list's own bounds (its offset) animate this frame.
    static func boundsAnimate(_ host: Host) -> Bool {
        (host.view.layer.animationKeys() ?? []).contains { $0.hasPrefix("bounds") }
    }

    /// Lets the main run loop run for `seconds` (a frame at 60 Hz by default): applies, layout and
    /// the animation clock all move.
    private func pump(_ seconds: TimeInterval = 1.0 / 60) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Shows `ids` and puts row `anchor` `below` pt under the list's top, every row above it laid
    /// out at its measured height on the way down.
    private func show(_ ids: [String], in host: Host, anchor: String, below: CGFloat) throws {
        host.list.update(model: Self.model(ids, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        pump()
        let index = try #require(ids.firstIndex(of: anchor))
        var offset: CGFloat = 0
        while true {
            host.view.layoutIfNeeded()
            let frame = try #require(host.view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame)
            let wanted = frame.minY - below - host.view.adjustedContentInset.top
            guard offset < wanted else { break }
            offset = min(wanted, offset + host.view.bounds.height / 2)
            host.view.contentOffset.y = offset
        }
        // Placed until the layout holds still (a pass can still size rows it just brought on).
        for _ in 0..<5 {
            host.view.layoutIfNeeded()
            let frame = try #require(host.view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame)
            let wanted = frame.minY - below - host.view.adjustedContentInset.top
            guard abs(host.view.contentOffset.y - wanted) > 0.25 else { break }
            host.view.contentOffset.y = wanted
            pump()
        }
        // One frame drawn at the final offset, so what is read next is what the screen shows.
        pump()
    }

    /// Plays 40 ticks of 1-3 moves, inserts and deletes among the rows above the screen (4 frames
    /// apart), in `scene`, and measures what the rows on screen did.
    private func play(_ scene: Scene, live: Bool, compensation: WorkspacesListController.LiveCompensation) throws -> (Measure, WorkspacesListController) {
        let host = host(live: live, compensation: compensation)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        if scene != .atRest { host.list.fingerMoves = { _ in true } }
        let tracked = (300..<330).map { "w\($0)" }.filter { Self.top(host, $0) != nil }
        #expect(tracked.count >= 8, "only \(tracked.count) tracked rows on screen")
        var start: [String: CGFloat] = [:]
        for id in tracked { start[id] = Self.top(host, id) }
        var rng = LiveStructureRandom(seed: 0x1B)
        var step: CGFloat = scene == .underFinger ? 1.5 : scene == .coasting ? 12 : 0
        var scrolled: CGFloat = 0
        var fresh = 0
        var version = 1
        var measure = Measure()
        var cells: [String: ObjectIdentifier] = [:]
        for id in tracked { cells[id] = host.list.drawnCell(of: WorkspacesListModel.rowID(id)).map(ObjectIdentifier.init) }
        for tick in 0..<40 {
            let rowsBefore = ids.count
            // Every change is above the screen: among the rows before w300, and the first 250 rows.
            for _ in 0..<(1 + Int(rng.next() % 3)) {
                let limit = UInt64(min(250, (ids.firstIndex(of: "w300") ?? 250) - 1))
                switch rng.next() % 3 {
                case 0:
                    let from = Int(rng.next() % limit), to = Int(rng.next() % limit)
                    ids.insert(ids.remove(at: from), at: to)
                case 1:
                    ids.insert("n\(fresh)", at: Int(rng.next() % limit))
                    fresh += 1
                default:
                    ids.remove(at: Int(rng.next() % limit))
                }
                measure.changes += 1
            }
            version += 1
            host.list.update(model: Self.model(ids, version: version), actions: host.actions, animated: false, membershipKey: 0)
            for frame in 0..<4 {
                if step > 0 {
                    // The rows must move by what the list scrolled, not by the step asked for: a
                    // coast's last steps are under a pixel, and the offset moves in whole pixels.
                    let before = host.view.contentOffset.y
                    host.view.contentOffset.y += step
                    scrolled += host.view.contentOffset.y - before
                    measure.asked += step
                    if scene == .coasting { step *= 0.97 }
                }
                pump()
                measure.frames += 1
                if Self.boundsAnimate(host) { measure.boundsAnimated += 1 }
                if frame == 0, host.list.shownItemIDs(inSection: "recent") != ids.map(WorkspacesListModel.rowID) {
                    measure.staleFrames += 1
                }
                for id in tracked {
                    let cell = host.list.drawnCell(of: WorkspacesListModel.rowID(id)).map(ObjectIdentifier.init)
                    defer { cells[id] = cell }
                    guard let first = start[id], let drawn = Self.top(host, id) else { continue }
                    let height = host.list.drawnCell(of: WorkspacesListModel.rowID(id))?.bounds.height ?? 0
                    func onScreen(_ y: CGFloat) -> Bool { y + height > 0 && y < host.view.bounds.height }
                    // A row on screen, or one that should be: drawn anywhere else, nobody sees it.
                    guard onScreen(drawn) || onScreen(first - scrolled) else {
                        measure.offScreen += 1
                        continue
                    }
                    let drift = abs(drawn - (first - scrolled))
                    if drift > measure.maxDrift {
                        measure.worst = String(format: "tick=%ld frame=%ld id=%@ drawn=%.1f want=%.1f newCell=%ld moving=%ld rowsDelta=%ld offset=%.1f",
                                               tick, frame, id, Double(drawn), Double(first - scrolled), cell != cells[id] ? 1 : 0,
                                               host.list.isMoving(WorkspacesListModel.rowID(id)) ? 1 : 0, ids.count - rowsBefore,
                                               Double(host.view.contentOffset.y))
                    }
                    if drift > 0.5, measure.first.isEmpty {
                        // Laid out: the layout's place on screen; model: the cell's frame without
                        // its animations, against the list's bounds.
                        let path = host.list.shownItemIDs(inSection: "recent").firstIndex(of: WorkspacesListModel.rowID(id))
                            .map { IndexPath(item: $0, section: 0) }
                        let laid = path.flatMap { host.view.layoutAttributesForItem(at: $0)?.frame.minY }.map { $0 - host.view.contentOffset.y }
                        let cell = host.list.drawnCell(of: WorkspacesListModel.rowID(id))
                        let model = cell.map { $0.layer.frame.minY - host.view.layer.bounds.minY }
                        // The cell's own index path, as UIKit has it, against the row's; the layout's
                        // answer for the screen's rect against its answer for the one item; the
                        // cell's animations; and what the settle pass found.
                        let cellPath = cell.flatMap { host.view.indexPath(for: $0) }
                        let inRect = path.flatMap { want in
                            host.view.collectionViewLayout.layoutAttributesForElements(in: host.view.bounds)?
                                .first { $0.representedElementCategory == .cell && $0.indexPath == want }?.frame.minY
                        }.map { $0 - host.view.contentOffset.y }
                        let keys = (cell?.layer.animationKeys() ?? []).joined(separator: "+")
                        // Whether UIKit counts the cell as shown, and whether it is hidden or clear.
                        let listed = cell.map { host.view.visibleCells.contains($0) } ?? false
                        measure.first = String(format: "tick=%ld frame=%ld id=%@ drawn=%.1f want=%.1f laid=%.1f inRect=%.1f model=%.1f path=%ld cellPath=%ld listed=%ld hidden=%ld alpha=%.2f rowsDelta=%ld anchored=%ld unsettled=%ld slid=%ld leaving=%ld settled=%ld inLayout=%ld keys=[%@] firstSettled=[%@]",
                                               tick, frame, id, Double(drawn), Double(first - scrolled), Double(laid ?? .nan), Double(inRect ?? .nan),
                                               Double(model ?? .nan), path?.item ?? -1, cellPath?.item ?? -1, listed ? 1 : 0,
                                               cell?.isHidden == true ? 1 : 0, Double(cell?.alpha ?? -1),
                                               ids.count - rowsBefore, host.list.anchoredApplyCount, host.list.unsettledRestoreCount,
                                               host.list.liveSlidRows, host.list.liveLeavingRows, host.list.settledCells,
                                               host.list.settledInLayout, keys, host.list.firstSettledCell)
                    }
                    measure.maxDrift = max(measure.maxDrift, drift)
                    measure.driftSum += drift
                    measure.samples += 1
                }
            }
        }
        measure.scrolled = scrolled
        // The last animation ends; the rows hold.
        pump(0.5)
        for id in tracked {
            guard let first = start[id], let drawn = Self.top(host, id) else { continue }
            let height = host.list.drawnCell(of: WorkspacesListModel.rowID(id))?.bounds.height ?? 0
            guard drawn + height > 0 && drawn < host.view.bounds.height else { continue }
            measure.maxDrift = max(measure.maxDrift, abs(drawn - (first - scrolled)))
        }
        return (measure, host.list)
    }

    /// Live structure, as it ships on (`screenSpace`): no drift, no stale frame, every structure
    /// change through the animated path, at rest, under a finger and coasting. Nothing on screen
    /// moved, so nothing on screen animates, and the list's bounds never animate.
    @Test(arguments: Scene.allCases)
    func changesAboveTheScreenLeaveTheRowsOnScreenInPlace(_ scene: Scene) throws {
        let (measure, list) = try play(scene, live: true, compensation: .screenSpace)
        print("P1B-LIVE scene=\(scene) comp=screenSpace live=on \(measure) animated=\(list.liveAnimatedCount) unanimated=\(list.unanimatedStructureCount) reduceMotion=\(list.reduceMotionStructureCount) slid=\(list.liveSlidRows) fadedIn=\(list.liveFadedInRows) leaving=\(list.liveLeavingRows) settled=\(list.settledCells) inLayout=\(list.settledInLayout) firstSettled=[\(list.firstSettledCell)]")
        #expect(measure.maxDrift <= 0.5, "the rows on screen drifted \(measure.maxDrift) pt (\(scene)): \(measure) settled=\(list.settledCells) firstSettled=[\(list.firstSettledCell)]")
        #expect(measure.staleFrames == 0, "\(measure.staleFrames) frames showed an order older than the model (\(scene))")
        #expect(list.unanimatedStructureCount == 0, "\(list.unanimatedStructureCount) structure changes applied without animation")
        #expect(list.liveAnimatedCount > 0)
        #expect(measure.boundsAnimated == 0, "the list's bounds animated in \(measure.boundsAnimated) frames (\(scene))")
        if scene == .atRest {
            #expect(list.liveSlidRows + list.liveFadedInRows + list.liveLeavingRows == 0,
                    "rows on screen animated for changes above the screen: slid \(list.liveSlidRows), faded in \(list.liveFadedInRows), left \(list.liveLeavingRows)")
        }
    }

    /// The other ways to keep the rows in place, and today's list (switch off), measured for the
    /// report only: their numbers are printed, nothing is expected of them.
    @Test(arguments: Scene.allCases)
    func theOtherWaysMeasured(_ scene: Scene) throws {
        for compensation in [WorkspacesListController.LiveCompensation.animationBlock, .afterApply, .layoutTarget] {
            let (measure, list) = try play(scene, live: true, compensation: compensation)
            print("P1B-LIVE scene=\(scene) comp=\(compensation) live=on \(measure) animated=\(list.liveAnimatedCount) unanimated=\(list.unanimatedStructureCount)")
        }
        let (measure, list) = try play(scene, live: false, compensation: .animationBlock)
        print("P1B-LIVE scene=\(scene) comp=- live=off \(measure) held=\(list.deferredReorderCount) unanimatedWhileScrolling=\(list.unanimatedWhileScrollingCount)")
    }

    /// A change among the rows on screen animates: the rows below it slide, the rows above it stay.
    @Test func aChangeOnScreenAnimatesAndTheRowsAboveItStay() throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        let above = (300..<305).map { "w\($0)" }
        let below = (305..<312).map { "w\($0)" }
        var start: [String: CGFloat] = [:]
        for id in above + below { start[id] = Self.top(host, id) }
        #expect(start.count == above.count + below.count, "not every row is on screen")
        ids.insert("n0", at: try #require(ids.firstIndex(of: "w305")))
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        var slid = false
        var maxDrift: CGFloat = 0
        for _ in 0..<30 {
            pump()
            if below.contains(where: { host.list.isMoving(WorkspacesListModel.rowID($0)) }) { slid = true }
            for id in above {
                guard let first = start[id], let drawn = Self.top(host, id) else { continue }
                maxDrift = max(maxDrift, abs(drawn - first))
            }
        }
        let moved = (Self.top(host, "w305") ?? 0) - (start["w305"] ?? 0)
        print(String(format: "P1B-LIVE scene=onScreenInsert comp=screenSpace live=on slid=%ld aboveMaxDrift=%.2f belowMoved=%.1f animated=%ld unanimated=%ld",
                     slid ? 1 : 0, Double(maxDrift), Double(moved), host.list.liveAnimatedCount, host.list.unanimatedStructureCount))
        #expect(slid, "the rows below the new row did not animate")
        #expect(maxDrift <= 0.5, "the rows above the new row moved \(maxDrift) pt")
        #expect(moved > 20, "the rows below the new row did not make room for it (\(moved) pt)")
        #expect(host.list.unanimatedStructureCount == 0)
    }

    /// A row on screen goes to the top of the list (a Mac's agent wants the person, a row moved
    /// there): it leaves where it was, the rows below it slide up into its place, and the rows above
    /// it stay, although a row came at the top of the list above them all (the offset moves a row,
    /// with no animation of the list's own). Under a finger too.
    @Test(arguments: [Scene.atRest, .underFinger])
    func aRowOnScreenGoingToTheTopLeavesTheRowsAboveItInPlace(_ scene: Scene) throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        if scene == .underFinger { host.list.fingerMoves = { _ in true } }
        let above = (300..<305).map { "w\($0)" }
        let below = (306..<311).map { "w\($0)" }
        var start: [String: CGFloat] = [:]
        for id in above + below + ["w305"] { start[id] = Self.top(host, id) }
        #expect(start.count == above.count + below.count + 1, "not every row is on screen")
        ids.insert(ids.remove(at: try #require(ids.firstIndex(of: "w305"))), at: 0)
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        var slid = false
        var maxDrift: CGFloat = 0
        var boundsAnimated = 0
        var scrolled: CGFloat = 0
        for _ in 0..<30 {
            if scene == .underFinger {
                let before = host.view.contentOffset.y
                host.view.contentOffset.y += 1.5
                scrolled += host.view.contentOffset.y - before
            }
            pump()
            if Self.boundsAnimate(host) { boundsAnimated += 1 }
            if below.contains(where: { host.list.isMoving(WorkspacesListModel.rowID($0)) }) { slid = true }
            for id in above {
                guard let first = start[id], let drawn = Self.top(host, id) else { continue }
                maxDrift = max(maxDrift, abs(drawn - (first - scrolled)))
            }
        }
        let rose = (start["w306"] ?? 0) - scrolled - (Self.top(host, "w306") ?? 0)
        // The copy of the row that went goes when its fade ends (0.3 s; a loaded simulator's run loop
        // can come back late, so up to 2 s).
        let waitUntil = Date().addingTimeInterval(2)
        while host.list.leavingCopiesShown > 0, Date() < waitUntil { pump() }
        print(String(format: "P1B-LIVE scene=onScreenToTop-%@ comp=screenSpace live=on slid=%ld aboveMaxDrift=%.2f belowRose=%.1f boundsAnimated=%ld leaving=%ld",
                     scene.rawValue, slid ? 1 : 0, Double(maxDrift), Double(rose), boundsAnimated, host.list.liveLeavingRows))
        #expect(host.list.shownItemIDs(inSection: "recent") == ids.map(WorkspacesListModel.rowID), "the list shows an older order")
        #expect(slid, "the rows below the row that went did not slide into its place")
        #expect(maxDrift <= 0.5, "the rows above the row that went moved \(maxDrift) pt")
        #expect(rose > 20, "the rows below the row that went did not move up into its place (\(rose) pt)")
        // The row that went was drawn out, and its copy is gone once its fade ends.
        #expect(host.list.leavingCopiesShown == 0, "\(host.list.leavingCopiesShown) copies of rows that went are still in the list")
        #expect(boundsAnimated == 0, "the list's bounds animated in \(boundsAnimated) frames")
        #expect(host.list.liveLeavingRows >= 1, "the row that went was not drawn out")
    }

    /// A row on screen moves far down the list, off screen: it is drawn out where it was (its own
    /// cell or a copy) for the length of the animation, never gone from one frame to the next. UIKit
    /// can list such a row among its visible items after the apply and hide its cell a pass later;
    /// a slide put on that cell was cut off, and the stress bench saw the row vanish (2026-12-16).
    @Test(arguments: [Scene.atRest, .underFinger])
    func aRowOnScreenMovedFarDownIsDrawnOutNeverVanishes(_ scene: Scene) throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        if scene == .underFinger { host.list.fingerMoves = { _ in true } }
        let mover = "w306"
        #expect(Self.top(host, mover) != nil, "the row to move is not on screen")
        ids.insert(ids.remove(at: try #require(ids.firstIndex(of: mover))), at: ids.count - 5)
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        var vanished = 0
        var frames = 0
        // While the animation runs (by its clock, not a count of frames: a loaded simulator's run
        // loop comes back late, and after the animation the row is off screen and drawn by nothing,
        // as it should be): each frame the row is drawn by its cell or by a copy.
        let ends = CACurrentMediaTime() + WorkspacesListController.structureDuration * 0.8
        while CACurrentMediaTime() < ends {
            if scene == .underFinger { host.view.contentOffset.y += 1.5 }
            pump()
            guard CACurrentMediaTime() < ends else { break }
            frames += 1
            if Self.top(host, mover) == nil, host.list.leavingCopiesShown == 0 { vanished += 1 }
        }
        print(String(format: "P1B-LIVE scene=onScreenFarDown-%@ comp=screenSpace live=on vanished=%ld of %ld leaving=%ld notCopied=%ld",
                     scene.rawValue, vanished, frames, host.list.liveLeavingRows, host.list.liveLeavingRowsNotCopied))
        #expect(host.list.shownItemIDs(inSection: "recent") == ids.map(WorkspacesListModel.rowID), "the list shows an older order")
        #expect(vanished == 0, "the row that moved off screen was drawn by nothing in \(vanished) frames")
        #expect(host.list.liveLeavingRows >= 1, "the row that moved off screen was not drawn out")
    }

    /// A row on screen the Mac removes fades out where it was: its copy is taken before the apply,
    /// which takes its cell out of the list. Copied after, each removed row on screen had nothing
    /// to copy and was gone from one frame to the next (57 vanishes in burst-40, 2026-12-17).
    @Test(arguments: [Scene.atRest, .underFinger])
    func aRowOnScreenRemovedFadesOutNeverVanishes(_ scene: Scene) throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        if scene == .underFinger { host.list.fingerMoves = { _ in true } }
        let removed = ["w303", "w306"]
        for id in removed { #expect(Self.top(host, id) != nil, "the row to remove is not on screen") }
        ids.removeAll { removed.contains($0) }
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        var vanished = 0
        var frames = 0
        let ends = CACurrentMediaTime() + WorkspacesListController.structureDuration * 0.8
        while CACurrentMediaTime() < ends {
            if scene == .underFinger { host.view.contentOffset.y += 1.5 }
            pump()
            guard CACurrentMediaTime() < ends else { break }
            frames += 1
            if host.list.leavingCopiesShown < removed.count { vanished += 1 }
        }
        print(String(format: "P1B-LIVE scene=onScreenRemoved-%@ comp=screenSpace live=on vanished=%ld of %ld leaving=%ld notCopied=%ld",
                     scene.rawValue, vanished, frames, host.list.liveLeavingRows, host.list.liveLeavingRowsNotCopied))
        #expect(host.list.shownItemIDs(inSection: "recent") == ids.map(WorkspacesListModel.rowID), "the list shows an older order")
        #expect(host.list.liveLeavingRowsNotCopied == 0, "\(host.list.liveLeavingRowsNotCopied) removed rows on screen had no copy")
        #expect(host.list.liveLeavingRows >= removed.count, "the removed rows were not drawn out")
        #expect(vanished == 0, "a removed row was drawn by nothing in \(vanished) frames")
    }

    /// A row pushed past the bottom edge keeps sliding when the list then brings its place back on
    /// screen: its cell slides with its copy. With the slide only on the copy, the cell showed at
    /// its place at once, one or two rows from where the copy still slid (7 snaps of 61 to 123 pt
    /// under flings on the bench, 2026-12-17).
    @Test func aRowPushedPastAnEdgeStillSlidesWhenTheListBringsItBack() throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        let lowest = try #require((300..<330).map { "w\($0)" }.last { id in
            Self.top(host, id).map { $0 < host.view.bounds.height - 10 } ?? false
        }, "no row is on screen")
        // Two rows come under the row being read: every row below them goes down two rows.
        ids.insert(contentsOf: ["n0", "n1"], at: try #require(ids.firstIndex(of: "w302")))
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        pump()
        host.view.contentOffset.y += 140
        pump()
        let back = Self.top(host, lowest)
        let moving = host.list.isMoving(WorkspacesListModel.rowID(lowest))
        print(String(format: "P1B-LIVE scene=pushedPastEdgeBroughtBack comp=screenSpace live=on cell=%@ moving=%@ copies=%ld",
                     back == nil ? "none" : "shown", moving ? "yes" : "no", host.list.leavingCopiesShown))
        if back != nil {
            #expect(moving, "the row pushed past the edge came back at its place with no slide")
        } else {
            #expect(host.list.leavingCopiesShown >= 1, "the row pushed past the edge is drawn by nothing")
        }
    }

    /// A removed row's copy stays where it is on screen when a later change above the screen moves
    /// the list's offset to keep the rows on screen in place. Left where it was in the content, the
    /// copy jumped on screen by what came above: on the busiest bench a row's copy went a header's
    /// height up, over the row above it, and the place it had been fading in was empty (2026-12-17).
    @Test func aLeavingRowsCopyStaysOnScreenWhenALaterChangeMovesTheOffset() throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        #expect(Self.top(host, "w303") != nil, "the row to remove is not on screen")
        ids.removeAll { $0 == "w303" }
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        pump()
        pump()
        let copy = try #require(host.list.leavingCopyFrames.first, "the removed row has no copy")
        let onScreen = copy.minY - host.view.contentOffset.y
        let offset = host.view.contentOffset.y
        // Two rows come far above the screen: the offset moves by their height.
        ids.insert(contentsOf: ["n0", "n1"], at: 10)
        host.list.update(model: Self.model(ids, version: 3), actions: host.actions, animated: false, membershipKey: 0)
        pump()
        let moved = host.view.contentOffset.y - offset
        let after = try #require(host.list.leavingCopyFrames.first, "the copy went before its fade ended")
        let drift = (after.minY - host.view.contentOffset.y) - onScreen
        print(String(format: "P1B-LIVE scene=copyKeepsPlace comp=screenSpace live=on offsetMoved=%.1f copyDrift=%.1f moved=%ld",
                     Double(moved), Double(drift), host.list.leavingCopiesMoved))
        #expect(abs(moved) > 1, "the change above the screen did not move the offset: the test measures nothing")
        #expect(abs(drift) < 0.5, "the removed row's copy jumped \(drift) pt on screen")
    }

    /// A second change while the rows below a new row still slide: they go on from where they are
    /// drawn to their newer place (each slide adds to the one running), never jumping.
    @Test func aSecondChangeMidSlideGoesOnFromWhereTheRowsAreDrawn() throws {
        let host = host(live: true, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        let watched = "w308"
        let first = try #require(Self.top(host, watched))
        let row = try #require(host.list.drawnCell(of: WorkspacesListModel.rowID(watched))?.bounds.height)
        var last = first
        var maxStep: CGFloat = 0
        for change in 0..<2 {
            ids.insert("n\(change)", at: try #require(ids.firstIndex(of: "w305")))
            host.list.update(model: Self.model(ids, version: 2 + change), actions: host.actions, animated: false, membershipKey: 0)
            for _ in 0..<(change == 0 ? 6 : 30) {
                pump()
                guard let drawn = Self.top(host, watched) else { continue }
                maxStep = max(maxStep, abs(drawn - last))
                last = drawn
            }
        }
        let moved = last - first
        print(String(format: "P1B-LIVE scene=secondChangeMidSlide comp=screenSpace live=on maxStep=%.2f moved=%.1f row=%.1f",
                     Double(maxStep), Double(moved), Double(row)))
        // A jump is a whole row in one frame; two 0.3 s slides stacked move it well under that.
        #expect(maxStep < row * 0.6, "the row jumped \(maxStep) pt in one frame (a row is \(row) pt)")
        #expect(moved > row * 1.5, "the row did not make room for both new rows (\(moved) pt, a row is \(row) pt)")
    }

    /// (C) for the report: rows that came above the screen while the person read further down are
    /// sized when they come on (their height was an estimate until then); scrolling up through
    /// them, the rows already on screen should move with the finger alone. Measured, not expected:
    /// P4's height class in the index is what fixes it.
    @Test(arguments: [true, false])
    func scrollingUpThroughRowsThatCameWhileAwayMeasured(_ live: Bool) throws {
        let host = host(live: live, compensation: .screenSpace)
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        try show(ids, in: host, anchor: "w300", below: 120)
        let at = try #require(ids.firstIndex(of: "w299"))
        ids.insert(contentsOf: (0..<30).map { "n\($0)" }, at: at)
        host.list.update(model: Self.model(ids, version: 2), actions: host.actions, animated: false, membershipKey: 0)
        pump(0.5)
        var maxStepError: CGFloat = 0
        var errorSum: CGFloat = 0
        var samples = 0
        for _ in 0..<150 {
            let visible = host.view.indexPathsForVisibleItems.compactMap { ip -> (String, CGFloat)? in
                let id = host.list.shownItemIDs(inSection: "recent")[ip.item]
                return host.list.drawnTop(of: id).map { (id, $0) }
            }
            host.view.contentOffset.y -= 8
            pump()
            for (id, before) in visible {
                guard let after = host.list.drawnTop(of: id) else { continue }
                let error = abs((after - before) - 8)
                maxStepError = max(maxStepError, error)
                errorSum += error
                samples += 1
            }
        }
        print(String(format: "P1B-LIVE scene=scrollUpThroughNew comp=animationBlock live=%@ maxStepError=%.2f meanStepError=%.3f samples=%ld",
                     live ? "on" : "off", Double(maxStepError), samples == 0 ? 0 : Double(errorSum) / Double(samples), samples))
    }
}

/// A seeded generator (SplitMix64): every run plays the same changes.
private struct LiveStructureRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif

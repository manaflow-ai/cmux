#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// ``PagedListProbe/offsetCorrected`` (I8-10): a port's probe watches `contentOffset` by key-value
/// observing and must tell the scroll's moves from the list's and UIKit's own. The hook reports every
/// move that is not the scroll's, before the notification of the set it is part of, and every move no
/// notification shows at all (a bounds-only set). A port that adds each delta to the offset it last saw
/// then reads each notification's move as the scroll's alone, and the two add up to the offset's move.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListOffsetHookTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 100
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .leading)
        }
    }

    /// A port's probe as FeedShiftProbe keeps it: the offset it last saw, the moves the notifications
    /// show from it (the scroll's), and the hook's deltas (the corrections).
    @MainActor final class Port {
        var last: CGFloat = 0
        var scroll: CGFloat = 0
        var corrected: CGFloat = 0
        var corrections: [CGFloat] = []
        var notifications = 0

        func notified(_ offset: CGFloat) {
            notifications += 1
            scroll += offset - last
            last = offset
        }

        func hook(_ delta: CGFloat) {
            corrections.append(delta)
            corrected += delta
            last += delta
        }

        func reset(at offset: CGFloat) {
            last = offset
            scroll = 0
            corrected = 0
            corrections = []
            notifications = 0
        }
    }

    @MainActor struct Rig {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let port: Port
        let watch: NSKeyValueObservation
        var list: PagedListCollectionView { controller.collectionView }
    }

    private func makeRig(rows: [Row]) -> Rig {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        let controller = PagedListController<Row, RowView>(direction: .down, row: { RowView(row: $0) },
                                                           edgeView: { _, _ in AnyView(EmptyView()) })
        controller.animatesNewest = false
        let list = controller.collectionView
        list.frame = CGRect(x: 0, y: 100, width: 402, height: 600)
        root.view.addSubview(list)
        window.makeKeyAndVisible()
        let port = Port()
        let probe = PagedListProbe()
        probe.offsetCorrected = { [port] delta in port.hook(delta) }
        controller.probe = probe
        let watch = list.observe(\.contentOffset, options: []) { [port] view, _ in
            MainActor.assumeIsolated { port.notified(view.contentOffset.y) }
        }
        controller.update(items: rows, edge: .end)
        settle(list)
        return Rig(window: window, controller: controller, port: port, watch: watch)
    }

    /// Lays the list out and commits the frame, turning the run loop between passes (no sleep).
    private func settle(_ list: UICollectionView) {
        for _ in 0 ..< 6 {
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// Moves the offset from Swift through the list's own type, as the list's code does: the setter is
    /// `dynamic`, so a `contentOffset` observer sees it as it sees UIKit's pan and deceleration.
    private func scroll(_ list: PagedListCollectionView, to y: CGFloat) {
        list.contentOffset.y = y
    }

    private func scroll(_ list: PagedListCollectionView, by dy: CGFloat) {
        list.contentOffset.y += dy
    }

    private func top(_ list: UICollectionView, _ item: Int) -> CGFloat? {
        guard let attributes = list.layoutAttributesForItem(at: IndexPath(item: item, section: 0)) else { return nil }
        return list.convert(attributes.frame.origin, to: nil).y
    }

    /// A move with no `contentOffset` set (UIKit's bounds-level move): no notification shows it, the
    /// hook does, at once and by its size.
    @Test func aBoundsOnlyMoveIsReportedAndNoNotificationShowsIt() throws {
        let rig = makeRig(rows: (0 ..< 200).map { Row(id: $0) })
        defer { rig.window.isHidden = true }
        let list = rig.list
        scroll(list, to: 3000)
        settle(list)
        rig.port.reset(at: list.contentOffset.y)
        var bounds = list.bounds
        bounds.origin.y += 37
        (list as UIView).bounds = bounds
        #expect(rig.port.corrections.count == 1 && abs(rig.port.corrected - 37) < 0.01, "the hook told \(rig.port.corrections)")
        #expect(rig.port.notifications == 0, "a bounds-only set notified \(rig.port.notifications) times")
        // The next scroll step reads as itself, not as 37 pt more.
        list.deceleratesInTests = true
        defer { list.deceleratesInTests = false }
        scroll(list, by: 6)
        #expect(abs(rig.port.scroll - 6) < 0.01, "the step read \(rig.port.scroll) pt, not 6")
        #expect(abs(rig.port.corrected - 37) < 0.01, "the corrections came to \(rig.port.corrected) pt")
        _ = rig.watch
    }

    /// The scroll's own step (a fling's set, no row sizing) tells the hook nothing: it is all the
    /// notification's.
    @Test func aFlingStepIsTheNotificationsAlone() throws {
        let rig = makeRig(rows: (0 ..< 200).map { Row(id: $0) })
        defer { rig.window.isHidden = true }
        let list = rig.list
        // Rows near the top, measured when the list first laid out.
        scroll(list, to: 200)
        settle(list)
        rig.port.reset(at: list.contentOffset.y)
        list.deceleratesInTests = true
        defer { list.deceleratesInTests = false }
        let start = list.contentOffset.y
        for _ in 0 ..< 5 {
            scroll(list, by: 8)
            list.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let net = list.contentOffset.y - start
        #expect(abs(rig.port.scroll - 40) < 0.01, "the notifications read \(rig.port.scroll) pt for five 8 pt steps")
        #expect(abs(rig.port.corrected) < 0.01, "the hook told \(rig.port.corrections) for a plain fling")
        #expect(abs((rig.port.scroll + rig.port.corrected) - net) < 0.01, "scroll \(rig.port.scroll) + corrected \(rig.port.corrected) is not the net move \(net)")
        _ = rig.watch
    }

    /// A fling into rows never drawn: rows above the reader measure on their way into view and the
    /// layout moves the offset for them (its invalidation context's `contentOffsetAdjustment`). The hook
    /// tells each correction, the layout's deltas exactly; the notifications read the fling's steps
    /// alone, and the two add up to the offset's move.
    @Test func theLayoutsAdjustmentMidFlingIsReported() throws {
        // Taller than the list's estimate, so each row measures as it first comes into view.
        let rig = makeRig(rows: (0 ..< 300).map { Row(id: $0, height: 100) })
        defer { rig.window.isHidden = true }
        let list = rig.list
        let layout = try #require(list.collectionViewLayout as? PagedListLayout)
        var layoutDeltas: CGFloat = 0
        let original = layout.corrected
        layout.corrected = { delta, attributes in
            layoutDeltas += delta
            original?(delta, attributes)
        }
        let estimated = try #require(list.layoutAttributesForItem(at: IndexPath(item: 120, section: 0)))
        try #require(abs(estimated.frame.height - 100) > 1, "row 120 has its real height before it was drawn")
        rig.port.reset(at: list.contentOffset.y)
        let correctionsBefore = layout.corrections
        list.deceleratesInTests = true
        defer { list.deceleratesInTests = false }
        let start = list.contentOffset.y
        // The fling lands deep in rows never drawn, then coasts up a few steps (rows above come into
        // view and measure).
        let jump = estimated.frame.minY + 20 - list.adjustedContentInset.top - start
        scroll(list, by: jump)
        settle(list)
        #expect(abs(rig.port.scroll - jump) < 0.5, "the notifications read \(rig.port.scroll) pt for the fling's \(jump) pt jump")
        #expect(abs((rig.port.scroll + rig.port.corrected) - (list.contentOffset.y - start)) < 0.01, "the jump's scroll \(rig.port.scroll) + corrected \(rig.port.corrected) is not its net move \(list.contentOffset.y - start)")
        // The coast: rows above the reader come into view and measure; the row read stays with the steps.
        let coastStart = list.contentOffset.y
        rig.port.reset(at: coastStart)
        layoutDeltas = 0
        let readItem = try #require(list.indexPathForItem(at: CGPoint(x: 10, y: coastStart + list.adjustedContentInset.top + 200))?.item)
        let readBefore = try #require(top(list, readItem))
        var steps: CGFloat = 0
        // Far enough up that rows the jump never laid out come into view above the reader and measure.
        for _ in 0 ..< 60 {
            scroll(list, by: -30)
            steps -= 30
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        settle(list)
        let net = list.contentOffset.y - coastStart
        let readAfter = try #require(top(list, readItem))
        #expect(layout.corrections > correctionsBefore, "no row above the reader measured with the layout's correction")
        #expect(abs(layoutDeltas) > 1, "the layout corrected nothing while coasting")
        // Every correction the coast needed was told: the row read moved by the steps alone, so what the
        // offset moved beyond them (the hook's) is the layout's adjustment and the list's hold, to the point.
        #expect(abs((readAfter - readBefore) + steps) <= 0.5, "the row read moved \(readAfter - readBefore) pt for \(steps) pt of steps")
        #expect(abs(rig.port.corrected - (net - steps)) < 0.01, "the hook told \(rig.port.corrected) pt, the offset moved \(net - steps) pt beyond the steps")
        #expect(abs(rig.port.corrected) > 1, "the hook told no correction while coasting (\(rig.port.corrections))")
        #expect(abs(rig.port.scroll - steps) < 0.5, "the notifications read \(rig.port.scroll) pt for the fling's \(steps) pt")
        #expect(abs((rig.port.scroll + rig.port.corrected) - net) < 0.01, "scroll \(rig.port.scroll) + corrected \(rig.port.corrected) is not the net move \(net)")
        _ = rig.watch
    }

    /// A row above a decelerating reader grows by 60 pt in an update: the list puts the reader back with
    /// a correction. The hook tells all 60 pt, the notifications read no scroll, and the reader stays.
    @Test func anUpdatesCorrectionMidFlingIsReported() throws {
        var rows = (0 ..< 200).map { Row(id: $0, height: 100) }
        let rig = makeRig(rows: rows)
        defer { rig.window.isHidden = true }
        let list = rig.list
        // Every row up to 31 measured on the way down; then row 30 cut by the top edge, 50 pt of it above,
        // so row 31 is the row read and row 30 (on screen, so it sizes again) is above it.
        for _ in 0 ..< 30 {
            scroll(list, by: 100)
            settle(list)
        }
        let row30 = try #require(list.layoutAttributesForItem(at: IndexPath(item: 30, section: 0)))
        scroll(list, to: row30.frame.minY + 50 - list.adjustedContentInset.top)
        settle(list)
        let before = try #require(top(list, 32))
        rig.port.reset(at: list.contentOffset.y)
        let start = list.contentOffset.y
        list.deceleratesInTests = true
        defer { list.deceleratesInTests = false }
        rows[30].height = 160
        rig.controller.update(items: rows, edge: .end)
        settle(list)
        let net = list.contentOffset.y - start
        let after = try #require(top(list, 32))
        #expect(abs(after - before) <= 0.5, "the reader's row moved \(after - before) pt")
        #expect(abs(net - 60) < 0.5, "the offset moved \(net) pt for a 60 pt row above")
        #expect(abs(rig.port.corrected - 60) < 0.5, "the hook told \(rig.port.corrected) pt (\(rig.port.corrections))")
        #expect(abs(rig.port.scroll) < 0.01, "the notifications read \(rig.port.scroll) pt of scroll in an update")
        #expect(abs((rig.port.scroll + rig.port.corrected) - net) < 0.01, "scroll \(rig.port.scroll) + corrected \(rig.port.corrected) is not the net move \(net)")
        _ = rig.watch
    }

    /// The Feed's case (I8-10): rows arrive at the top of a `.down` list while the reader is deep and the
    /// list decelerates. Whatever UIKit moves inside the apply, set or bounds-only, the hook tells it:
    /// the notifications read no scroll, the reader stays, and the two add up to the offset's move.
    @Test func arrivalsAboveADeceleratingReaderAreAllCorrections() throws {
        var rows = (0 ..< 200).map { Row(id: 1000 + $0, height: 100) }
        let rig = makeRig(rows: rows)
        defer { rig.window.isHidden = true }
        let list = rig.list
        for _ in 0 ..< 30 {
            scroll(list, by: 100)
            settle(list)
        }
        guard let readAt = list.indexPathForItem(at: CGPoint(x: 10, y: list.contentOffset.y + list.adjustedContentInset.top + 150)) else {
            Issue.record("no row under the reader")
            return
        }
        let reading = rows[readAt.item].id
        let before = try #require(top(list, readAt.item))
        rig.port.reset(at: list.contentOffset.y)
        // A plain observer as well (no hook): the put-back after each apply reaches it (on a membership edit
        // out of view, the update's own offset set before its pass), so it sees the net move.
        let watcher = Port()
        watcher.reset(at: list.contentOffset.y)
        let plain = list.observe(\.contentOffset, options: []) { [watcher] view, _ in
            MainActor.assumeIsolated { watcher.notified(view.contentOffset.y) }
        }
        defer { plain.invalidate() }
        // Moves no notification can show (a bounds-only move UIKit makes) are added to what it saw.
        let unnotifiedStart = list.unnotifiedMoves
        let start = list.contentOffset.y
        list.deceleratesInTests = true
        defer { list.deceleratesInTests = false }
        for arrival in 0 ..< 4 {
            rows.insert(Row(id: arrival, height: 52), at: 0)
            rig.controller.update(items: rows, edge: .end)
            list.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        settle(list)
        let net = list.contentOffset.y - start
        let index = try #require(rows.firstIndex { $0.id == reading })
        let after = try #require(top(list, index))
        #expect(abs(after - before) <= 0.5, "the reader's row moved \(after - before) pt")
        // Off screen the new rows may still hold the layout's estimate: the offset moved by their height
        // as laid out, whatever it is.
        #expect(net > 100, "the offset moved \(net) pt for four rows above")
        #expect(abs(rig.port.scroll) < 0.01, "the notifications read \(rig.port.scroll) pt of scroll in the arrivals")
        #expect(abs((rig.port.scroll + rig.port.corrected) - net) < 0.01, "scroll \(rig.port.scroll) + corrected \(rig.port.corrected) is not the net move \(net)")
        #expect(abs((watcher.scroll + list.unnotifiedMoves - unnotifiedStart) - net) < 0.01, "a plain observer saw \(watcher.scroll) pt (and \(list.unnotifiedMoves - unnotifiedStart) pt unnotified) of the arrivals' net \(net) pt")
        #expect(watcher.notifications >= 4, "the four put-backs notified \(watcher.notifications) times")
        _ = rig.watch
    }

    /// The root of I8-10: the list's own Swift writes of the offset reach every `contentOffset` observer.
    /// A plain observer (no hook) sees each write once, and the moves it sees add up to the offset's net
    /// move: a Swift `=` and `+=`, the list's correction (an update's put-back) and its deliberate move
    /// (the jump to the newest row). The override's own work runs once per write.
    @Test func everyMoveTheListMakesReachesAContentOffsetObserver() throws {
        var rows = (0 ..< 200).map { Row(id: $0, height: 100) }
        let rig = makeRig(rows: rows)
        defer { rig.window.isHidden = true }
        let list = rig.list
        // A plain observer: no hook, every notification's move counted.
        let watcher = Port()
        watcher.reset(at: list.contentOffset.y)
        let plain = list.observe(\.contentOffset, options: []) { [watcher] view, _ in
            MainActor.assumeIsolated { watcher.notified(view.contentOffset.y) }
        }
        defer { plain.invalidate() }
        // Moves no notification can show (a bounds-only move UIKit makes) are added to what it saw.
        let unnotifiedStart = list.unnotifiedMoves
        let start = list.contentOffset.y

        // Swift writes through the list's own type: one notification and one setter run each.
        let setsBefore = list.offsetSets
        list.contentOffset.y = start + 40
        list.contentOffset.y += 12
        #expect(watcher.notifications == 2, "two Swift writes notified \(watcher.notifications) times")
        #expect(list.offsetSets - setsBefore == 2, "two Swift writes ran the setter \(list.offsetSets - setsBefore) times")
        #expect(abs(watcher.scroll - 52) < 0.01, "the observer saw \(watcher.scroll) pt of the writes' 52")

        // Deep in the list, then the row cut by the top edge grows: the list's correction puts the reader back.
        for _ in 0 ..< 30 {
            list.contentOffset.y += 100
            settle(list)
        }
        let row30 = try #require(list.layoutAttributesForItem(at: IndexPath(item: 30, section: 0)))
        list.contentOffset.y = row30.frame.minY + 50 - list.adjustedContentInset.top
        settle(list)
        // Mid-fling, as the Feed's case (the list puts the reader back with its own correction then).
        list.deceleratesInTests = true
        let beforeUpdate = list.contentOffset.y
        let observedBeforeUpdate = watcher.scroll + list.unnotifiedMoves
        let notifiedBeforeUpdate = watcher.notifications
        rows[30].height = 160
        rig.controller.update(items: rows, edge: .end)
        settle(list)
        list.deceleratesInTests = false
        let updateMove = list.contentOffset.y - beforeUpdate
        #expect(abs(updateMove) > 1, "the update moved the offset \(updateMove) pt for a row above that grew")
        #expect(abs((watcher.scroll + list.unnotifiedMoves - observedBeforeUpdate) - updateMove) < 0.01, "the observer saw \(watcher.scroll + list.unnotifiedMoves - observedBeforeUpdate) pt of the update's \(updateMove) pt")
        #expect(watcher.notifications > notifiedBeforeUpdate, "the update's put-back notified no observer")

        // The jump to the newest row: the list's deliberate move.
        let beforeJump = list.contentOffset.y
        let observedBeforeJump = watcher.scroll + list.unnotifiedMoves
        rig.controller.newest.jump()
        settle(list)
        let jumpMove = list.contentOffset.y - beforeJump
        #expect(jumpMove < -100, "the jump moved the offset \(jumpMove) pt")
        #expect(abs((watcher.scroll + list.unnotifiedMoves - observedBeforeJump) - jumpMove) < 0.01, "the observer saw \(watcher.scroll + list.unnotifiedMoves - observedBeforeJump) pt of the jump's \(jumpMove) pt")

        let net = list.contentOffset.y - start
        #expect(abs((watcher.scroll + list.unnotifiedMoves - unnotifiedStart) - net) < 0.01, "the observer saw \(watcher.scroll) pt (and \(list.unnotifiedMoves - unnotifiedStart) pt unnotified) of the net \(net) pt")
        _ = rig.watch
    }
}
#endif

#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Live values on a sectioned list while it scrolls (verify/paged-list.md, "Live values"): a busy
/// Mac changes rows' values many times a second (the Workspaces list: titles, statuses, a working
/// agent's report). Each such update draws the changed rows on screen in place: no snapshot, no
/// diff, no layout pass and no reader anchor per update; a row whose height changes sizes on its own
/// and the reader stays put. A scroll from code holds reorders as a finger does.
@MainActor
@Suite(.serialized) struct PagedListLiveValuesTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var tall = false
        var tick = 0
        /// Room under the row's text (a row that grows by a known height).
        var extra: CGFloat = 0
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text(row.tall ? "Row \(row.id) · \(row.tick)\nsecond line" : "Row \(row.id) · \(row.tick)")
                .font(.body)
                .padding(.vertical, 10)
                .padding(.bottom, row.extra)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let holder: UIView
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var a: [Row]
        var b: [Row]

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.holdsReorders = true
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            a = (0 ..< 20).map { Row(id: $0) }
            b = (20 ..< 120).map { Row(id: $0) }
        }

        isolated deinit {
            window.isHidden = true
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        func show() {
            controller.update(sections: [PagedListSection("a", items: a, header: "A"), PagedListSection("b", items: b, header: "B")], edge: .end)
        }

        /// Changes row `id`'s value (in whichever section it is).
        func change(_ id: Int, _ edit: (inout Row) -> Void) {
            if let at = a.firstIndex(where: { $0.id == id }) { edit(&a[at]) }
            if let at = b.firstIndex(where: { $0.id == id }) { edit(&b[at]) }
        }

        func indexPath(of id: Int) -> IndexPath? {
            for section in 0 ..< list.numberOfSections {
                for item in 0 ..< list.numberOfItems(inSection: section) {
                    let path = IndexPath(item: item, section: section)
                    if controller.rowID(at: path) == id { return path }
                }
            }
            return nil
        }

        func top(_ id: Int) -> CGFloat? {
            guard let path = indexPath(of: id), let attributes = list.layoutAttributesForItem(at: path) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
        }

        func height(_ id: Int) -> CGFloat? {
            indexPath(of: id).flatMap { list.layoutAttributesForItem(at: $0)?.frame.height }
        }

        func rows(inSection id: String) -> [Int] {
            for section in 0 ..< list.numberOfSections {
                guard let key = list.dataSourceSectionKey(section), case .rows(id, _, _) = key else { continue }
                return (0 ..< list.numberOfItems(inSection: section)).compactMap { controller.rowID(at: IndexPath(item: $0, section: section)) }
            }
            return []
        }

        /// Puts row `id`'s top `below` points under the list's top edge (negative: the edge cuts it).
        func place(_ id: Int, below: CGFloat = 0) {
            for _ in 0 ..< 3 {
                guard let path = indexPath(of: id), let minY = list.layoutAttributesForItem(at: path)?.frame.minY else { return }
                list.contentOffset.y = minY - list.adjustedContentInset.top - below
                settle()
            }
        }
    }

    /// Under a finger, rows on screen change value many times (one grows, one shrinks back): an update
    /// that keeps every row's height draws in place, one that changes a row's height on screen sizes it
    /// inside the update, the grown row is taller, and the row being read never moves.
    @Test func valuesChangeInPlaceUnderAFingerAndTheReaderStays() throws {
        let host = Host()
        host.show()
        host.settle()
        host.list.tracksInTests = true
        host.place(40)
        let before = try #require(host.top(40))
        let short = try #require(host.height(43))
        let applies = host.controller.applies
        let inPlace = host.controller.inPlaceApplies
        let resized = host.controller.resizedValueApplies
        for tick in 1 ... 24 {
            for id in [40, 41, 42, 43, 44] { host.change(id) { $0.tick = tick } }
            // Row 43 grows on odd ticks and stays tall from tick 21 on.
            host.change(43) { $0.tall = tick % 2 == 1 || tick > 20 }
            host.show()
            host.settle()
            let now = try #require(host.top(40))
            #expect(abs(now - before) <= 0.5, "tick \(tick): the row being read moved \(now - before) pt")
        }
        let tall = try #require(host.height(43))
        // What the cell draws and would size to, for a failure's message.
        let cell = host.indexPath(of: 43).flatMap { host.list.cellForItem(at: $0) as? UICollectionViewCell & PagedListSizingView }
        let fits = cell.map { $0.contentView.systemLayoutSizeFitting(CGSize(width: $0.bounds.width, height: 0),
                                                                     withHorizontalFittingPriority: .required,
                                                                     verticalFittingPriority: .fittingSizeLevel).height }
        let current = cell?.sizing.isCurrent?()
        host.list.tracksInTests = false
        host.settle()
        let lifted = host.height(43)
        #expect(host.controller.applies == applies + 24)
        // Ticks 1-21 change row 43's height (it toggles, then stays tall); 22-24 keep every height.
        #expect(host.controller.resizedValueApplies - resized >= 21, "\(host.controller.resizedValueApplies - resized) updates sized a row inside the update")
        #expect(host.controller.inPlaceApplies - inPlace + host.controller.resizedValueApplies - resized == 24)
        #expect(host.controller.inPlaceApplies - inPlace >= 3, "the updates that kept every height did not draw in place")
        let detail = "row 43's new value showed in place (\(tall) pt, \(short) pt before; "
            + "cell fits \(String(describing: fits)), current \(String(describing: current)), "
            + "after the finger lifts \(String(describing: lifted)), measures \(host.controller.rowMeasures))"
        #expect(tall > short + 8, "\(detail)")
    }

    /// The row the top edge cuts grows and shrinks at rest: the rows below it, the ones read, stay put.
    @Test func aCutRowThatChangesHeightInPlaceKeepsTheRowsBelow() throws {
        let host = Host()
        host.show()
        host.settle()
        host.list.tracksInTests = true
        host.place(40, below: -12)
        host.list.tracksInTests = false
        host.controller.scrollViewDidEndDragging(host.list, willDecelerate: false)
        host.settle()
        let before = try #require(host.top(41))
        for tick in 1 ... 6 {
            host.change(40) {
                $0.tall = tick % 2 == 1
                $0.tick = tick
            }
            host.show()
            host.settle()
            let now = try #require(host.top(41))
            #expect(abs(now - before) <= 0.5, "tick \(tick): the row read under the cut row moved \(now - before) pt")
        }
    }

    enum Motion: CaseIterable {
        case rest, fling, slide
    }

    /// A row redrawn in place grows by 40 pt at rest, under a fling, and while the list slides to its
    /// newest end: it sizes inside the update, and the rows read stay within half a point (the frame
    /// measure judges every frame of the slide, which moves the rows on purpose).
    @Test(arguments: Motion.allCases) func aRowThatGrowsInPlaceKeepsTheReader(_ motion: Motion) throws {
        let host = Host()
        var worst: CGFloat = 0
        var detail = ""
        let probe = PagedListProbe()
        probe.frameShift = { shift in worst = max(worst, abs(shift)) }
        probe.shiftDetail = { shift, text in if abs(shift) >= worst { detail = text } }
        host.controller.probe = probe
        host.show()
        host.settle()
        let resized = host.controller.resizedValueApplies
        switch motion {
        case .rest, .fling:
            // The row cut by the top edge grows: the rows under it, the ones read, stay put.
            host.list.tracksInTests = true
            host.place(40, below: -12)
            host.list.tracksInTests = false
            host.controller.scrollViewDidEndDragging(host.list, willDecelerate: false)
            host.settle()
            if motion == .fling { host.list.deceleratesInTests = true }
            defer { host.list.deceleratesInTests = false }
            let before = try #require(host.top(41))
            worst = 0
            host.change(40) { $0.extra = 40 }
            host.show()
            host.settle()
            let after = try #require(host.top(41))
            #expect(abs(after - before) <= 0.5, "\(motion): the row read under the grown row moved \(after - before) pt")
        case .slide:
            // At the top, rows arrive (the list stays at its top, I8-7); then a row on screen grows.
            host.controller.animatesNewest = true
            host.a.insert(contentsOf: [Row(id: 900), Row(id: 901)], at: 0)
            host.show()
            worst = 0
            host.change(3) { $0.extra = 40 }
            host.show()
            for _ in 0 ..< 40 {
                host.list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
            }
            #expect(worst <= 0.5, "slide: a row moved \(worst) pt in a frame the slide does not explain (\(detail))")
        }
        #expect(host.controller.resizedValueApplies == resized + 1, "\(motion): the grown row did not size inside its update")
        let grown = try #require(host.height(motion == .slide ? 3 : 40))
        #expect(grown > 70, "\(motion): the row drew \(grown) pt, not its grown height")
        if motion != .slide {
            #expect(worst <= 0.5, "\(motion): a row moved \(worst) pt in a frame the scroll does not explain (\(detail))")
        }
    }

    /// A row just above the top edge grows by 40 pt in place, during an upward scroll: whether UIKit
    /// still holds its cell (prepared ahead of the scroll: it sizes inside the update) or not (it sizes
    /// as it comes back into view, the layout's correction above the reader), the rows read stay
    /// within half a point.
    @Test func aRowJustAboveTheTopEdgeThatGrowsInPlaceKeepsTheReader() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(45)
        // An upward scroll, a few steps.
        host.list.tracksInTests = true
        defer { host.list.tracksInTests = false }
        for _ in 0 ..< 3 {
            host.list.contentOffset.y -= 6
            host.list.layoutIfNeeded()
        }
        let edge = host.list.contentOffset.y + host.list.adjustedContentInset.top
        let readingPath = try #require(host.list.indexPathsForVisibleItems.sorted().first { path in
            (host.list.layoutAttributesForItem(at: path)?.frame.minY ?? -1) >= edge - 0.5
        })
        let reading = try #require(host.controller.rowID(at: readingPath))
        // The last row wholly above the top edge.
        let above = try #require((0 ..< 120).last { id in
            guard let path = host.indexPath(of: id), let frame = host.list.layoutAttributesForItem(at: path)?.frame else { return false }
            return frame.maxY <= edge - 0.5
        })
        let held = host.indexPath(of: above).flatMap { host.list.cellForItem(at: $0) }.map { !$0.isHidden } ?? false
        let before = try #require(host.top(reading))
        let resized = host.controller.resizedValueApplies
        host.change(above) { $0.extra = 40 }
        host.show()
        host.settle()
        // Back up over it: it comes into view at its new height.
        for _ in 0 ..< 3 {
            host.list.contentOffset.y -= 6
            host.list.layoutIfNeeded()
        }
        let scrolled = try #require(host.top(reading)) - before - 18
        #expect(abs(scrolled) <= 0.5, "row \(reading), read under row \(above) that grew above the top edge (cell held: \(held)), moved \(scrolled) pt")
        if held {
            #expect(host.controller.resizedValueApplies == resized + 1, "row \(above)'s held cell did not size inside its update")
        }
    }

    /// A row whose value changes while it is off screen (perhaps prepared ahead of the scroll) shows
    /// its new value as it comes into view.
    @Test func aRowChangedOffScreenShowsItsNewValueInView() throws {
        let host = Host()
        host.show()
        host.settle()
        let short = try #require(host.height(1))
        host.change(70) {
            $0.tall = true
            $0.tick = 1
        }
        host.show()
        host.settle()
        #expect(host.controller.inPlaceApplies == 1)
        host.list.tracksInTests = true
        host.place(68)
        host.list.tracksInTests = false
        host.controller.scrollViewDidEndDragging(host.list, willDecelerate: false)
        host.settle()
        let tall = try #require(host.height(70))
        #expect(tall > short + 8, "row 70 came into view at \(tall) pt, its old value's height (\(short) pt)")
    }

    /// A cell the collection view prepared before a row's value changed, and that the redraw missed,
    /// shows the new value as it comes into view (`willDisplay`), at the new value's height.
    @Test func aCellPreparedBeforeAValueChangeShowsTheNewValueInView() throws {
        let host = Host()
        host.show()
        host.settle()
        let path = try #require(host.indexPath(of: 3))
        let cell = try #require(host.list.cellForItem(at: path) as? UICollectionViewCell & PagedListSizingView)
        let short = try #require(host.height(3))
        // The cell as UIKit prepares it ahead of the scroll: drawing row 3's value from before the change.
        let staleContent = cell.contentConfiguration
        let staleSizing = cell.sizing
        host.change(3) {
            $0.tall = true
            $0.tick = 1
        }
        host.show()
        #expect(cell.sizing.isCurrent?() == true, "the in-place redraw reached the cell")
        cell.contentConfiguration = staleContent
        cell.sizing = staleSizing
        #expect(cell.sizing.isCurrent?() == false)
        let missed = host.controller.staleOnDisplay
        // It comes into view, as UIKit shows a prepared cell.
        host.controller.collectionView(host.list, willDisplay: cell, forItemAt: path)
        #expect(host.controller.staleOnDisplay == missed + 1)
        #expect(cell.sizing.isCurrent?() == true, "the cell came into view drawing row 3's old value")
        host.settle()
        let tall = try #require(host.height(3))
        #expect(tall > short + 8, "row 3 showed at \(tall) pt, its old value's height (\(short) pt)")
    }

    /// Every row's value changes as the list scrolls a step at a time: the redraw reaches every cell the
    /// collection view holds, the ones prepared ahead too, so no cell comes into view at an old value.
    @Test func noCellComesIntoViewAtAnOldValueWhileValuesChangeAndTheListScrolls() {
        let host = Host()
        host.show()
        host.settle()
        host.list.tracksInTests = true
        let missed = host.controller.staleOnDisplay
        let inPlace = host.controller.inPlaceApplies
        for step in 1 ... 40 {
            for id in 0 ..< 120 { host.change(id) { $0.tick = step } }
            host.show()
            for case let cell as UICollectionViewCell & PagedListSizingView in host.list.subviews {
                #expect(cell.sizing.isCurrent?() != false, "step \(step): a cell the list holds kept an old value")
            }
            host.list.contentOffset.y += 30
            host.settle()
        }
        host.list.tracksInTests = false
        #expect(host.controller.inPlaceApplies == inPlace + 40)
        #expect(host.controller.staleOnDisplay == missed, "cells came into view at an old value")
    }

    /// A scroll from code (a screen's, VoiceOver's, an auto-scroller's, the list rig's: no finger flag)
    /// is the reader's: while it moves the list, a reorder waits as it does under a finger, the rows'
    /// values still update, and it lands once the list rests.
    @Test func aReorderWaitsWhileTheListScrollsFromCode() throws {
        let host = Host()
        host.show()
        host.settle()
        // A step from code, as the rig's display link takes one each frame.
        host.place(40)
        host.a.remove(at: 5)
        host.b.insert(Row(id: 5), at: 0)
        host.change(44) { $0.tall = true }
        // The step lands right before the update, so a stalled host can't age it past the 0.1 s window.
        host.list.contentOffset.y += 1
        host.show()
        #expect(host.controller.heldReorders == 1, "the reorder landed under the scroll from code")
        #expect(host.rows(inSection: "a").contains(5))
        host.list.layoutIfNeeded()
        let atRest = try #require(host.top(40))
        // Where row 40 and the offset are at each step, for a failure's message.
        var steps = ["held: top \(atRest) offset \(host.list.contentOffset.y) applies \(host.controller.applies)"]
        // The rig stops: the rest check lands the reorder within its 0.1 s window.
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        steps.append("rested: top \(host.top(40) ?? -1) offset \(host.list.contentOffset.y) applies \(host.controller.applies) restores \(host.controller.restores)")
        host.settle()
        steps.append("settled: top \(host.top(40) ?? -1) offset \(host.list.contentOffset.y) row 5 \(host.top(5) ?? -1) row 41 \(host.top(41) ?? -1)")
        #expect(host.controller.restedReorders == 1)
        #expect(host.rows(inSection: "b").first == 5, "the reorder landed at rest")
        let after = try #require(host.top(40))
        let moved = "the row being read moved \(after - atRest) pt as the held reorder landed "
            + "(\(steps.joined(separator: "; ")))"
        #expect(abs(after - atRest) <= 0.5, "\(moved)")
    }
}
#endif

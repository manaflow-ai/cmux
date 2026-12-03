#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Rows that come or go out of view while the list scrolls (verify/paged-list.md, "Rows that come or
/// go out of view"): a busy Mac's row from a page not read yet moves to the top of its section many
/// times a second (the Workspaces list, ws-500-live8), and a windowed list drops a row at its far end.
/// Each such update edits the shown snapshot: no full snapshot, no diff of every row, no restore pass
/// after it; the update's own pass keeps the row being read, and no row is measured again.
@MainActor
@Suite(.serialized) struct PagedListMembershipTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)")
                .font(.body)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var a = (0 ..< 20).map { Row(id: $0) }
        var b = (20 ..< 220).map { Row(id: $0) }
        /// The newer edge: `.more` shows its spinner on top, as a window that left the newest rows does.
        var newer: PagedListEdge = .end
        /// Sections shown above a, between a and b, and under b; and whether a shows.
        var above: [(id: String, rows: [Row])] = []
        var middle: [(id: String, rows: [Row])] = []
        var below: [(id: String, rows: [Row])] = []
        var showsA = true

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            // A paging edge as tall as a spinner row (one shows only when a test sets ``newer``).
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(Color.clear.frame(height: 44)) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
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
            func sections(_ list: [(id: String, rows: [Row])]) -> [PagedListSection<Row>] {
                list.map { PagedListSection($0.id, items: $0.rows, header: $0.id.uppercased()) }
            }
            var shown = sections(above)
            if showsA { shown.append(PagedListSection("a", items: a, header: "A")) }
            shown += sections(middle)
            shown.append(PagedListSection("b", items: b, header: "B"))
            shown += sections(below)
            controller.update(sections: shown, edge: .end, newerEdge: newer)
        }

        /// The rows sections the list shows, by id, in order.
        func sectionIDs() -> [String] {
            (0 ..< list.numberOfSections).compactMap { section in
                guard let key = list.dataSourceSectionKey(section), case .rows(let id, _, _) = key else { return nil }
                return id
            }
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

        func rows(inSection id: String) -> [Int] {
            for section in 0 ..< list.numberOfSections {
                guard let key = list.dataSourceSectionKey(section), case .rows(id, _, _) = key else { continue }
                return (0 ..< list.numberOfItems(inSection: section)).compactMap { controller.rowID(at: IndexPath(item: $0, section: section)) }
            }
            return []
        }

        /// Puts row `id`'s top `below` points under the list's top edge.
        func place(_ id: Int, below: CGFloat = 0) {
            for _ in 0 ..< 3 {
                guard let path = indexPath(of: id), let minY = list.layoutAttributesForItem(at: path)?.frame.minY else { return }
                list.contentOffset.y = minY - list.adjustedContentInset.top - below
                settle()
            }
        }
    }

    /// A fling coasts through the middle of a long section while, every step, a row the list has not
    /// shown moves to the section's top and the section's last row leaves: each update is an edit of
    /// the shown snapshot (no full rebuild, no restore pass), the row being read stays where the fling
    /// put it, no row is measured again, and the list shows the model's rows in the model's order.
    @Test func insertsAtTheTopDuringAFlingEditTheSnapshotAndKeepTheReader() throws {
        let host = Host()
        host.show()
        host.settle()
        // The rows the fling passes, measured once at rest (as a reader who came down to them has).
        host.place(170)
        host.place(130)
        host.place(150, below: 40)
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        let restores = host.controller.restores
        let measures = host.controller.rowMeasures
        host.list.deceleratesInTests = true
        defer { host.list.deceleratesInTests = false }
        let steps = 12
        for step in 1 ... steps {
            // The fling's step, a display frame of it.
            host.list.contentOffset.y += 8
            host.list.layoutIfNeeded()
            let before = try #require(host.top(152))
            host.b.insert(Row(id: 1000 + step), at: 0)
            host.b.removeLast()
            host.show()
            host.list.layoutIfNeeded()
            let after = try #require(host.top(152))
            #expect(abs(after - before) <= 0.5, "step \(step): the row being read moved \(after - before) pt")
        }
        #expect(host.controller.fullApplies == full, "\(host.controller.fullApplies - full) updates rebuilt the whole snapshot")
        #expect(host.controller.membershipApplies == edits + steps)
        #expect(host.controller.restores == restores, "\(host.controller.restores - restores) updates put the reader back after their pass")
        #expect(host.controller.rowMeasures - measures <= steps, "\(host.controller.rowMeasures - measures) rows measured again")
        host.settle()
        #expect(host.rows(inSection: "b") == host.b.map(\.id), "the list's rows are not the model's")
        #expect(host.rows(inSection: "a") == host.a.map(\.id))
    }

    /// At rest, rows that leave above the reader and arrive below the viewport keep the row being read
    /// exactly, through the update's own pass.
    @Test func rowsThatComeAndGoOutOfViewAtRestKeepTheReader() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(100, below: 20)
        let full = host.controller.fullApplies
        let restores = host.controller.restores
        let before = try #require(host.top(101))
        // Two rows above the reader leave, one arrives far below.
        host.b.removeAll { $0.id == 30 || $0.id == 31 }
        host.b.insert(Row(id: 2000), at: 180)
        host.show()
        host.list.layoutIfNeeded()
        let after = try #require(host.top(101))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt")
        #expect(host.controller.fullApplies == full)
        #expect(host.controller.restores == restores)
        host.settle()
        #expect(host.rows(inSection: "b") == host.b.map(\.id))
    }

    /// A list that holds reorders (`.pagedHoldsReorders()`), mid-fling: a row from a page not read yet
    /// moves to its section's top, above the reader. It waits with the order, as a reorder does (no
    /// snapshot while the list moves), and it lands when
    /// the list rests with the row being read where it was.
    @Test func anArrivalAboveTheReaderWaitsForRestWhenReordersAreHeld() throws {
        let host = Host()
        host.controller.holdsReorders = true
        host.show()
        host.settle()
        host.place(150, below: 40)
        let held = host.controller.heldArrivalsAbove
        let edits = host.controller.membershipApplies
        let full = host.controller.fullApplies
        host.list.deceleratesInTests = true
        host.list.contentOffset.y += 8
        host.list.layoutIfNeeded()
        let before = try #require(host.top(152))
        host.b.insert(Row(id: 1000), at: 0)
        host.show()
        host.list.layoutIfNeeded()
        #expect(host.controller.heldArrivalsAbove == held + 1, "the arrival above the reader did not wait")
        #expect(host.controller.membershipApplies == edits && host.controller.fullApplies == full, "a snapshot applied while the list moved")
        #expect(!host.rows(inSection: "b").contains(1000))
        let held1 = try #require(host.top(152))
        #expect(abs(held1 - before) <= 0.5, "the row being read moved \(held1 - before) pt while the arrival waited")
        // The fling ends: the rest check lands it within its 0.1 s window.
        host.list.deceleratesInTests = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        host.settle()
        #expect(host.rows(inSection: "b").first == 1000, "the arrival did not land at rest")
        let after = try #require(host.top(152))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt as the arrival landed")
    }

    /// A scroll from code (the list rig's, a screen's) carries the list down from its top: it stops
    /// following its newest row as a finger's scroll does, so a row arriving above the reader while it
    /// moves waits for rest like a reorder (before, the list still followed its newest row and every
    /// arrival took the follow path: I7-6 probe 9f2d4695).
    @Test func aScrollFromCodeStopsFollowingAndHoldsAnArrivalAbove() throws {
        let host = Host()
        host.controller.holdsReorders = true
        host.show()
        host.settle()
        host.place(150, below: 40)
        let held = host.controller.heldArrivalsAbove
        // A step from code right before the update, as the rig's display link takes one each frame.
        host.list.contentOffset.y += 2
        let before = try #require(host.top(152))
        host.b.insert(Row(id: 1000), at: 0)
        host.show()
        host.list.layoutIfNeeded()
        #expect(host.controller.heldArrivalsAbove == held + 1, "the arrival above the reader did not wait under a scroll from code")
        #expect(!host.rows(inSection: "b").contains(1000))
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        host.settle()
        #expect(host.rows(inSection: "b").first == 1000, "the arrival did not land at rest")
        let after = try #require(host.top(152))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt as the arrival landed")
    }

    /// The same list, mid-fling: a row that arrives below the reader applies at once.
    @Test func anArrivalBelowTheReaderAppliesAtOnceWhenReordersAreHeld() throws {
        let host = Host()
        host.controller.holdsReorders = true
        host.show()
        host.settle()
        host.place(150, below: 40)
        let held = host.controller.heldArrivalsAbove
        host.list.deceleratesInTests = true
        defer { host.list.deceleratesInTests = false }
        host.list.contentOffset.y += 8
        host.list.layoutIfNeeded()
        let before = try #require(host.top(152))
        let at = try #require(host.b.firstIndex { $0.id == 160 })
        host.b.insert(Row(id: 2000), at: at)
        host.show()
        host.list.layoutIfNeeded()
        #expect(host.controller.heldArrivalsAbove == held)
        #expect(host.rows(inSection: "b").contains(2000), "the arrival below the reader waited")
        let after = try #require(host.top(152))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt")
    }

    /// A row that comes into view, more rows than the edit takes, or a row that leaves one section for
    /// another take the full path: the snapshot rebuilt and the reader restored from its anchor.
    @Test func aRowInViewTakesTheFullPathHoweverManyRowsMove() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(100)
        let before = try #require(host.top(100))
        var full = host.controller.fullApplies
        // Into view, under the row being read.
        host.b.insert(Row(id: 3000), at: 82)
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1)
        full = host.controller.fullApplies
        // A window-sized move whose rows include one on screen: 60 rows above the reader leave with
        // the row just under it.
        let onScreen = try #require(host.b.firstIndex { $0.id == 102 })
        host.b.remove(at: onScreen)
        host.b.removeAll { (30 ..< 90).contains($0.id) }
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1)
        full = host.controller.fullApplies
        // The first row of b moves to a's end while a row arrives at b's top: nothing came or went
        // in view, but a row changed section.
        let moved = host.b.removeFirst()
        host.a.append(moved)
        host.b.insert(Row(id: 5000), at: 0)
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1)
        #expect(host.rows(inSection: "a").last == moved.id)
        let after = try #require(host.top(100))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt")
    }

    /// A windowed model's move at rest: 70 rows above the reader leave and 100 arrive below the
    /// viewport in one update (the window's trim and its read-ahead). Every one is out of view, so
    /// the update is an edit of the shown snapshot, however many rows: no full rebuild, no restore,
    /// and the row being read stays within 0.5 pt.
    @Test func aWindowSizedMoveOutOfViewIsAnEdit() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(100)
        let before = try #require(host.top(100))
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        let restores = host.controller.restores
        let measures = host.controller.rowMeasures
        host.b.removeAll { (20 ..< 90).contains($0.id) }
        host.b += (0 ..< 100).map { Row(id: 5000 + $0) }
        let start = CACurrentMediaTime()
        host.show()
        let ms = (CACurrentMediaTime() - start) * 1000
        let measuredInEdit = host.controller.rowMeasures - measures
        // What the edit of 170 rows cost on the main thread, and how many rows its pass measured
        // (the rows read back below the viewport are not laid out until they near it).
        Attachment.record("PLEDIT k=170 ms=\(String(format: "%.2f", ms)) measured=\(measuredInEdit) cells=\(host.list.visibleCells.count)", named: "pledit-new.txt")
        let after = try #require(host.top(100))
        host.settle()
        let settled = try #require(host.top(100))
        // The rows UIKit prepares ahead under the viewport (about a screen) size in the pass, as for
        // any scroll: no height is known for rows the list never showed. A model that sizes them
        // ahead (#73614's premeasure) makes those known. None of the rows past that is measured.
        let screenRows = Int((host.list.bounds.height / 40).rounded(.up)) + 2
        #expect(measuredInEdit <= screenRows, "the edit's pass measured \(measuredInEdit) rows, more than a screen ahead (\(String(format: "%.2f", ms)) ms)")
        #expect(host.controller.fullApplies == full, "the move took the full path")
        #expect(host.controller.membershipApplies == edits + 1)
        #expect(host.controller.restores == restores, "the move needed a restore after its pass")
        #expect(abs(after - before) <= 0.5, "row 100 moved \(after - before) pt with the move")
        #expect(abs(settled - before) <= 0.5, "row 100 moved \(settled - before) pt after the move")
        #expect(host.rows(inSection: "b").first == 90)
        #expect(host.rows(inSection: "b").suffix(100) == Array(5000 ..< 5100))
    }

    /// A window move whose 100 arriving rows have known heights (rows the list showed before, or a
    /// model that sized them ahead): the edit measures none, and its cost is the edit alone, attached
    /// to the run (`pledit-known.txt`) and bounded by a 60 Hz frame.
    @Test func aWindowMoveOfRowsWithKnownHeightsMeasuresNothing() throws {
        let host = Host()
        let back = (0 ..< 100).map { Row(id: 5000 + $0) }
        host.b += back
        host.show()
        host.settle()
        // Read down through the rows that will come back, so each has its height.
        for id in stride(from: 5000, through: 5099, by: 8) { host.place(id) }
        host.place(100)
        let before = try #require(host.top(100))
        // The window leaves them, then comes back with them.
        host.b.removeAll { $0.id >= 5000 }
        host.show()
        host.settle()
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        let measures = host.controller.rowMeasures
        host.b += back
        let start = CACurrentMediaTime()
        host.show()
        let ms = (CACurrentMediaTime() - start) * 1000
        let measured = host.controller.rowMeasures - measures
        let after = try #require(host.top(100))
        host.settle()
        let cost = "k=100 edit \(String(format: "%.2f", ms)) ms, \(measured) rows measured"
        #expect(host.controller.fullApplies == full, "the move took the full path (\(cost))")
        #expect(host.controller.membershipApplies == edits + 1, "\(cost)")
        #expect(measured == 0, "\(cost)")
        #expect(abs(after - before) <= 0.5, "row 100 moved \(after - before) pt (\(cost))")
        #expect(ms <= 16.7, "\(cost)")
        Attachment.record("PLEDIT \(cost)", named: "pledit-known.txt")
    }

    /// The same move as the window leaves the newest rows: the newer edge's spinner section appears
    /// on top in the same update, out of view with the rows that leave. The edit takes it and the
    /// reader stays within 0.5 pt. A spinner that leaves while on screen takes the full path.
    @Test func aMoveWhoseSpinnerAppearsOutOfViewIsAnEdit() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(100)
        let before = try #require(host.top(100))
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        host.a.removeAll { $0.id < 15 }
        host.b.removeAll { (20 ..< 90).contains($0.id) }
        host.b += (0 ..< 100).map { Row(id: 5000 + $0) }
        host.newer = .more
        host.show()
        let after = try #require(host.top(100))
        host.settle()
        let settled = try #require(host.top(100))
        #expect(host.controller.fullApplies == full, "the move with its spinner took the full path")
        #expect(host.controller.membershipApplies == edits + 1)
        let spinnerShown = (0 ..< host.list.numberOfSections).contains { host.list.dataSourceSectionKey($0) == .newerEdge }
        #expect(spinnerShown, "the spinner's section is not shown")
        #expect(abs(after - before) <= 0.5, "row 100 moved \(after - before) pt with the move")
        #expect(abs(settled - before) <= 0.5, "row 100 moved \(settled - before) pt after the move")

        // At the top, the spinner on screen: it leaving is the reader's to see.
        host.list.contentOffset.y = -host.list.adjustedContentInset.top
        host.settle()
        let atTop = host.controller.fullApplies
        host.newer = .end
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == atTop + 1, "a spinner that left on screen took the edit")
        let spinnerLeft = !(0 ..< host.list.numberOfSections).contains { host.list.dataSourceSectionKey($0) == .newerEdge }
        #expect(spinnerLeft, "the spinner's section is still shown")
    }

    /// A windowed model's move that reaches a section below the viewport, drops the section above the
    /// reader, and brings one back above it: each is an edit of the shown snapshot (the section and
    /// its rows inserted or deleted), no full rebuild and no restore, and the row being read stays
    /// within 0.5 pt (listperf 49866f18: Workspaces' window moves took the full path for these).
    @Test func aSectionThatComesOrGoesOutOfViewIsAnEdit() throws {
        let host = Host()
        host.show()
        host.settle()
        host.place(100, below: 20)
        let before = try #require(host.top(100))
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        let restores = host.controller.restores
        let steps: [(String, @MainActor (Host) -> Void)] = [
            ("a section under b, below the viewport", { $0.below = [("c", (0 ..< 40).map { Row(id: 6000 + $0) })] }),
            ("section a, above the reader, leaves", { $0.showsA = false }),
            ("a section above b, above the reader", { $0.above = [("z", (0 ..< 10).map { Row(id: 7000 + $0) })] }),
        ]
        for (at, step) in steps.enumerated() {
            step.1(host)
            host.show()
            let after = try #require(host.top(100))
            let moved = "\(step.0): row 100 moved \(after - before) pt"
            #expect(abs(after - before) <= 0.5, "\(moved)")
            #expect(host.controller.fullApplies == full, "\(step.0) took the full path")
            #expect(host.controller.membershipApplies == edits + at + 1, "\(step.0) was not an edit")
            #expect(host.controller.restores == restores, "\(step.0) needed a restore after its pass")
            host.list.layoutIfNeeded()
        }
        host.settle()
        let settled = try #require(host.top(100))
        let moved = "row 100 moved \(settled - before) pt after the moves"
        #expect(abs(settled - before) <= 0.5, "\(moved)")
        #expect(host.sectionIDs() == ["z", "b", "c"])
        #expect(host.rows(inSection: "z") == Array(7000 ..< 7010))
        #expect(host.rows(inSection: "b") == host.b.map(\.id))
        #expect(host.rows(inSection: "c") == Array(6000 ..< 6040))
    }

    /// A section that comes or goes where the reader sees it is the reader's to see: the full path,
    /// and the list shows the model's sections.
    @Test func aSectionThatComesOrGoesInViewTakesTheFullPath() throws {
        let host = Host()
        host.show()
        host.settle()
        // Rows 18 and 19 of a, then b's header and first rows, on screen.
        host.place(18)
        var full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        // A section between a and b, on screen.
        host.middle = [("m", (0 ..< 3).map { Row(id: 8000 + $0) })]
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1, "a section that came on screen took the edit")
        #expect(host.sectionIDs() == ["a", "m", "b"])
        full = host.controller.fullApplies
        // It leaves again, on screen.
        host.middle = []
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1, "a section that left on screen took the edit")
        full = host.controller.fullApplies
        // Section a leaves with its rows on screen.
        host.showsA = false
        host.show()
        host.settle()
        #expect(host.controller.fullApplies == full + 1, "a section that left from the screen took the edit")
        #expect(host.controller.membershipApplies == edits)
        #expect(host.sectionIDs() == ["b"])
        #expect(host.rows(inSection: "b") == host.b.map(\.id))
    }
}
#endif

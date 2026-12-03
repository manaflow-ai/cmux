#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// A `.down` list that follows its newest row at its top stays there as rows arrive above (I8-7): the
/// new rows show at the top, the ones read move down under them. UIKit's own offset restore inside
/// the update moved the list down by the new rows' height (it keeps the old first row), and the list
/// then counted itself away from its newest row: the Feed, with a row a second, never got back.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PagedListDownArrivalTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 120
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)")
                .frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var rows = (0 ..< 60).reversed().map { Row(id: $0) }
        /// Every away state the list reported.
        var aways: [Bool] = []

        init(animates: Bool) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 100, width: 402, height: 620))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = animates
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            controller.onAway = { [weak self] away in self?.aways.append(away) }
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

        /// Waits `seconds` with the run loop turning (springs, layout and SwiftUI sizing run).
        func wait(_ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.02)))
            }
        }

        /// The offset at the list's top.
        var top: CGFloat { -list.adjustedContentInset.top }

        /// The row at the top of the viewport.
        var firstShown: Int? {
            let point = CGPoint(x: list.bounds.midX, y: list.contentOffset.y + list.adjustedContentInset.top + 1)
            return list.indexPathForItem(at: point).flatMap { controller.rowID(at: $0) }
        }

        /// Rows `ids` arrive at the top, newest first.
        func arrive(_ ids: [Int]) {
            rows.insert(contentsOf: ids.reversed().map { Row(id: $0) }, at: 0)
            controller.update(items: rows, edge: .end)
        }

        /// Where the list is after an update: at its top, showing its newest row, not away.
        func check(_ label: String) {
            let offset = list.contentOffset.y
            #expect(abs(offset - top) <= 0.5, "\(label): offset \(offset), top \(top)")
            #expect(firstShown == rows.first?.id, "\(label): first row shown \(firstShown.map(String.init) ?? "-"), newest \(rows[0].id)")
            #expect(controller.followsNewest, "\(label): the list stopped following its newest row")
            #expect(!controller.newest.isAway, "\(label): the list counts itself away from its newest row")
        }
    }

    /// The request's case: at offset 0, following, three updates of two 120 pt rows at the top 0.3 s
    /// apart. After each apply (and after its layout settles) the list is at its top with the newest
    /// row first, and it never reports itself away. With the slide (the Feed) and without (Workspaces).
    @Test(arguments: [true, false])
    func rowsArrivingAtTheTopKeepTheListThere(animates: Bool) {
        let host = Host(animates: animates)
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        host.check("start")
        var next = 1000
        for round in 0 ..< 3 {
            host.arrive([next, next + 1])
            next += 2
            host.check("round \(round), right after the apply")
            host.wait(0.3)
            host.check("round \(round), 0.3 s on")
        }
        #expect(!host.aways.contains(true), "animates \(animates): the list reported itself away \(host.aways)")
    }

    /// A row a second for 10 s, as a busy Feed: the list is at its top after each one and never away.
    @Test(arguments: [true, false])
    func aRowASecondForTenSecondsKeepsTheListAtItsTop(animates: Bool) {
        let host = Host(animates: animates)
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        for n in 0 ..< 10 {
            host.arrive([2000 + n])
            host.check("arrival \(n), right after the apply")
            host.wait(1)
            host.check("arrival \(n), 1 s on")
        }
        #expect(!host.aways.contains(true), "animates \(animates): the list reported itself away \(host.aways)")
    }

    /// Off the top (a reader 600 pt down), rows that arrive above keep the rows read where they are and
    /// count on the indicator: the pin is only for a list at its top.
    @Test func rowsArrivingAboveAReaderOffTheTopKeepTheirRows() {
        let host = Host(animates: true)
        host.controller.update(items: host.rows, edge: .end)
        host.settle()
        host.list.contentOffset.y = host.top + 600
        host.settle()
        #expect(!host.controller.followsNewest, "a reader 600 pt down still followed the newest row")
        let reading = host.firstShown
        host.arrive([3000, 3001])
        host.settle()
        #expect(host.firstShown == reading, "the row read moved: \(host.firstShown.map(String.init) ?? "-") for \(reading.map(String.init) ?? "-")")
        #expect(host.controller.newest.arrived == 2, "arrivals counted \(host.controller.newest.arrived)")
    }
}
#endif

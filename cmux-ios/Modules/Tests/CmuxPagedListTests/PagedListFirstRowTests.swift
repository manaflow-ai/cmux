#if DEBUG
@testable import CmuxPagedList
import SwiftUI
import Testing
import UIKit

/// The list's first row knows it is the first (docs/paged-list.md, "The first row"): a row reads
/// `pagedListRowIsFirst` to draw what only the first row has, and the list draws a row again when
/// it becomes the first or stops being it, so no row keeps another's look.
@MainActor
@Suite(.serialized) struct PagedListFirstRowTests {
    struct Row: Identifiable, Equatable {
        let id: Int
    }

    /// What each row last drew for `pagedListRowIsFirst`, and how often it drew.
    @MainActor final class Log {
        var isFirst: [Int: Bool] = [:]
        var draws: [Int: Int] = [:]
    }

    struct RowView: View {
        let row: Row
        let log: Log
        @Environment(\.pagedListRowIsFirst) private var isFirst

        var body: some View {
            let _ = record()
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: 60, maxHeight: 60, alignment: .leading)
        }

        private func record() {
            log.isFirst[row.id] = isFirst
            log.draws[row.id, default: 0] += 1
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let log = Log()

        init() {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            let log = log
            controller = PagedListController(direction: .down, row: { RowView(row: $0, log: log) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
        }

        func show(_ ids: [Int]) {
            controller.update(items: ids.map { Row(id: $0) }, edge: .end)
            settle()
        }

        func settle() {
            for _ in 0 ..< 6 {
                controller.collectionView.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
    }

    @Test func onlyTheFirstRowIsTheFirst() {
        let host = Host()
        host.show([1, 2, 3])
        #expect(host.log.isFirst == [1: true, 2: false, 3: false])
    }

    @Test func aRowInsertedAboveTakesTheFirstPlace() {
        let host = Host()
        host.show([1, 2, 3])
        let drawsOfTwo = host.log.draws[2]
        host.show([0, 1, 2, 3])
        #expect(host.log.isFirst[0] == true)
        #expect(host.log.isFirst[1] == false, "the old first row is drawn again without the first row's look")
        #expect(host.log.draws[2] == drawsOfTwo, "a row whose place did not change is not drawn again")
    }

    @Test func removingTheFirstRowMakesTheNextOneFirst() {
        let host = Host()
        host.show([1, 2, 3])
        host.show([2, 3])
        #expect(host.log.isFirst[2] == true)
        #expect(host.log.isFirst[3] == false)
    }

    @Test func theFirstRowAcrossSectionsIsTheListsFirst() {
        let host = Host()
        host.controller.update(sections: [PagedListSection("a", items: [Row(id: 1)]), PagedListSection("b", items: [Row(id: 2)])],
                               edge: .end)
        host.settle()
        #expect(host.log.isFirst[1] == true)
        #expect(host.log.isFirst[2] == false, "the first row of a later section is not the list's first")
    }

    @Test func onlyAChangedFirstRowIsDrawnAgain() {
        #expect(PagedListFirstRow.redrawn(oldFirst: 1, newFirst: 1).isEmpty)
        #expect(PagedListFirstRow.redrawn(oldFirst: 1, newFirst: 0) == [1, 0])
        #expect(PagedListFirstRow.redrawn(oldFirst: nil, newFirst: 0) == [0])
        #expect(PagedListFirstRow.redrawn(oldFirst: 1, newFirst: nil as Int?) == [1])
    }
}
#endif

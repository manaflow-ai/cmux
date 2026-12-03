#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Rows whose height depends only on their shape (``PagedList/pagedHeightShape(_:)``, the Workspaces
/// list's one-line and two-line rows): a row the list never showed takes its shape's height at the
/// same width and text size, so a windowed list's rows read back from disk and a jump far down
/// measure nothing (ws-2000 probe: 197 rows measured in 45 edits, about 26 ms each). Rows of a list
/// with no shape are measured each, as before; a row's own measured height wins; another width or
/// text size measures again; and in debug builds a shape that promises one height for rows that draw
/// another is caught on its second row.
@MainActor
@Suite(.serialized) struct PagedListHeightShapeTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var lines: Int
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text("Row \(row.id)").font(.body)
                if row.lines > 1 { Text("Status of \(row.id)").font(.footnote) }
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Every third row has a status line, as a Workspaces row with a Mac's status does.
    static func row(_ id: Int) -> Row { Row(id: id, lines: id % 3 == 0 ? 2 : 1) }

    @MainActor final class Host {
        let window: UIWindow
        let holder: UIView
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }
        var rows = (0 ..< 200).map { PagedListHeightShapeTests.row($0) }

        init(shaped: Bool = true) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, row: { RowView(row: $0) }, edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            // As the Workspaces list: no shape at accessibility sizes, where lines may wrap.
            if shaped { controller.heightShape = { row, size in size.isAccessibilityCategory ? nil : AnyHashable(row.lines) } }
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
            show()
            settle()
        }

        isolated deinit {
            window.isHidden = true
        }

        func show() {
            controller.update(items: rows, edge: .end)
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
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

        func frame(_ id: Int) -> CGRect? {
            guard let path = indexPath(of: id) else { return nil }
            return list.layoutAttributesForItem(at: path)?.frame
        }

        func top(_ id: Int) -> CGFloat? {
            guard let frame = frame(id) else { return nil }
            return list.convert(frame.origin, to: nil).y
        }

        /// Puts row `id`'s top `below` points under the list's top edge.
        func place(_ id: Int, below: CGFloat = 0) {
            for _ in 0 ..< 3 {
                guard let minY = frame(id)?.minY else { return }
                list.contentOffset.y = minY - list.adjustedContentInset.top - below
                settle()
            }
        }
    }

    /// A jump far down a list of shaped rows: none of the rows it shows was shown before, and none
    /// is measured; each lays out at the height its shape's first row measured.
    @Test func aRowNeverShownTakesItsShapesHeight() throws {
        let host = Host()
        let one = try #require(host.frame(1)?.height)
        let two = try #require(host.frame(0)?.height)
        try #require(two > one + 8, "a two-line row is \(two) pt, a one-line row \(one) pt")
        // The first screen has two rows of each shape (rows 0, 3 two lines; 1, 2 one), so each shape's
        // debug check is spent before this point and the jump below measures none.
        let measures = host.controller.rowMeasures
        let hits = host.controller.shapeHits
        host.place(150)
        let measured = host.controller.rowMeasures - measures
        #expect(measured == 0, "the jump measured \(measured) rows of known shapes")
        #expect(host.controller.shapeHits > hits, "no row took its shape's height")
        let r150 = try #require(host.frame(150)?.height)
        let r151 = try #require(host.frame(151)?.height)
        #expect(abs(r150 - two) <= 0.5, "row 150 (two lines) is \(r150) pt, its shape \(two) pt")
        #expect(abs(r151 - one) <= 0.5, "row 151 (one line) is \(r151) pt, its shape \(one) pt")
        #expect(host.controller.shapeMismatches == 0)
    }

    /// The same jump in a list with no shape (the default): each row it shows is measured, as before.
    @Test func aListWithNoShapeMeasuresEachRow() throws {
        let host = Host(shaped: false)
        let measures = host.controller.rowMeasures
        host.place(150)
        let measured = host.controller.rowMeasures - measures
        #expect(measured >= 8, "the jump measured \(measured) rows with no shape")
        #expect(host.controller.shapeHits == 0)
    }

    /// A window's move at rest: 70 rows above the reader leave and 100 never shown arrive below it.
    /// The edit and the scroll down through the new rows measure none of them.
    @Test func aWindowMoveOfNeverShownShapedRowsMeasuresNothing() throws {
        let host = Host()
        host.place(100)
        let before = try #require(host.top(100))
        let full = host.controller.fullApplies
        let edits = host.controller.membershipApplies
        let measures = host.controller.rowMeasures
        host.rows.removeAll { (20 ..< 90).contains($0.id) }
        host.rows += (5000 ..< 5100).map { PagedListHeightShapeTests.row($0) }
        let start = CACurrentMediaTime()
        host.show()
        let ms = (CACurrentMediaTime() - start) * 1000
        let inEdit = host.controller.rowMeasures - measures
        let after = try #require(host.top(100))
        host.settle()
        let cost = "k=170 shaped edit \(String(format: "%.2f", ms)) ms, \(inEdit) rows measured"
        Attachment.record("PLEDIT \(cost)", named: "pledit-shaped.txt")
        #expect(inEdit == 0, "\(cost)")
        #expect(host.controller.fullApplies == full, "the move took the full path (\(cost))")
        #expect(host.controller.membershipApplies == edits + 1, "\(cost)")
        #expect(abs(after - before) <= 0.5, "row 100 moved \(after - before) pt (\(cost))")
        for id in stride(from: 5000, through: 5096, by: 8) { host.place(id) }
        let scrolled = host.controller.rowMeasures - measures
        #expect(scrolled == 0, "reading down through the new rows measured \(scrolled)")
    }

    /// Rows on screen whose value changes shape, one cut by the top edge above the row being read
    /// and one below it: each lays out at its new shape's height (read from the shape's entry) and
    /// the row being read, the first whose top is in view, stays within 0.5 pt. (A row whose new
    /// value draws at another height takes the snapshot path, as any such change does.)
    @Test func aValueThatChangesShapeKeepsTheReader() throws {
        let host = Host()
        let one = try #require(host.frame(1)?.height)
        let two = try #require(host.frame(0)?.height)
        // Row 97 read at 20 pt under the top edge: row 96 (two lines) is cut by the edge above it.
        host.place(97, below: 20)
        let before = try #require(host.top(97))
        let i96 = try #require(host.rows.firstIndex { $0.id == 96 })
        let i102 = try #require(host.rows.firstIndex { $0.id == 102 })
        try #require(host.rows[i96].lines == 2 && host.rows[i102].lines == 2)
        let p96 = try #require(host.indexPath(of: 96))
        let p102 = try #require(host.indexPath(of: 102))
        let shown = host.list.indexPathsForVisibleItems
        try #require(shown.contains(p96) && shown.contains(p102), "rows 96 and 102 are on screen")
        let hits = host.controller.shapeHits
        host.rows[i96].lines = 1
        host.rows[i102].lines = 1
        host.show()
        host.list.layoutIfNeeded()
        let after = try #require(host.top(97))
        host.settle()
        let settled = try #require(host.top(97))
        #expect(abs(after - before) <= 0.5, "row 97 moved \(after - before) pt with the change")
        #expect(abs(settled - before) <= 0.5, "row 97 moved \(settled - before) pt after it")
        #expect(host.controller.shapeHits > hits, "the new values' heights did not come from their shape")
        let r96 = try #require(host.frame(96)?.height)
        let r102 = try #require(host.frame(102)?.height)
        #expect(abs(r96 - one) <= 0.5, "row 96 is \(r96) pt with one line (\(one) pt; two: \(two) pt)")
        #expect(abs(r102 - one) <= 0.5, "row 102 is \(r102) pt with one line (\(one) pt)")
    }

    /// Another width or text size is another height: a shape measured at one is not used at the other
    /// (xxxLarge: the rows still have a shape there).
    @Test func anotherWidthOrTextSizeMeasuresAgain() throws {
        let host = Host()
        let small = try #require(host.frame(4)?.height)
        var measures = host.controller.rowMeasures
        host.list.frame.size.width = 300
        host.settle()
        let atWidth = host.controller.rowMeasures - measures
        #expect(atWidth >= 2, "\(atWidth) rows measured at the new width: a shape's height was used at another width")
        measures = host.controller.rowMeasures
        host.list.traitOverrides.preferredContentSizeCategory = .extraExtraExtraLarge
        host.list.updateTraitsIfNeeded()
        host.settle()
        let atSize = host.controller.rowMeasures - measures
        #expect(atSize >= 2, "\(atSize) rows measured at the larger text size")
        let large = try #require(host.frame(4)?.height)
        #expect(large > small + 3, "row 4 is \(large) pt at the larger text size, \(small) pt before")
        host.list.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        host.list.updateTraitsIfNeeded()
        host.settle()
        #expect(host.controller.shapeMismatches == 0)
    }

    /// Rows on screen as the text size changes to an accessibility size, where the shape closure
    /// gives none: it is asked again at the size each row is sized at, so no row there takes a
    /// shape's height (a shape worked out when the cell was configured, at the old size, did).
    @Test func aChangeToAnAccessibilitySizeAsksTheShapeAgain() throws {
        let host = Host()
        let hits = host.controller.shapeHits
        let measures = host.controller.rowMeasures
        let shown = host.list.indexPathsForVisibleItems.count
        host.list.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        host.list.updateTraitsIfNeeded()
        host.settle()
        #expect(host.controller.shapeHits == hits, "\(host.controller.shapeHits - hits) rows took a shape's height at an accessibility size")
        // Each shape's rows measured each (UIKit may keep a cut row's old size until it shows).
        let measured = host.controller.rowMeasures - measures
        #expect(measured >= 2, "\(measured) rows measured at the accessibility size, \(shown) on screen")
        host.list.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        host.list.updateTraitsIfNeeded()
        host.settle()
    }

    /// A row's own measured height wins over its shape's: rows measured before the list had shapes
    /// keep their heights when a shape that would size them otherwise is learned.
    @Test func aRowsOwnHeightWinsOverItsShape() throws {
        let host = Host(shaped: false)
        let two = try #require(host.frame(3)?.height)
        let one = try #require(host.frame(4)?.height)
        // One shape for every row: rows 150 and on learn the one-line height for it.
        host.controller.heightShape = { _, _ in AnyHashable("row") }
        let hits = host.controller.shapeHits
        host.place(151)
        #expect(host.controller.shapeHits > hits, "no row far down took the shape's height")
        host.place(0)
        // What the cache gives each row's cell now (the layout may keep its attributes on the way back).
        for (id, own) in [(3, two), (4, one)] {
            let path = try #require(host.indexPath(of: id))
            let cell = try #require(host.list.cellForItem(at: path) as? (UICollectionViewCell & PagedListSizingView))
            let known = cell.sizing.knownHeight?(cell.bounds.width, cell.traitCollection.preferredContentSizeCategory)
            #expect(known.map { abs($0 - own) <= 0.5 } == true, "row \(id): the cache gives \(String(describing: known)) pt, its own measure \(own) pt")
            let drawn = try #require(host.frame(id)?.height)
            #expect(abs(drawn - own) <= 0.5, "row \(id) is \(drawn) pt, its own measure \(own) pt")
        }
    }

    /// A shape that promises one height for rows that draw another (every row one shape here) is
    /// caught in debug builds: its second row is measured, and the difference is counted and logged.
    @Test func aShapeThatPromisesTheWrongHeightIsCaught() throws {
        let host = Host(shaped: false)
        // Every other row has two lines, so any two rows next to each other draw at two heights.
        host.rows = (0 ..< 200).map { Row(id: $0, lines: $0 % 2 == 0 ? 2 : 1) }
        host.show()
        host.settle()
        host.controller.heightShape = { _, _ in AnyHashable("row") }
        host.place(150)
        #expect(host.controller.shapeMismatches >= 1, "rows of one and two lines shared a shape and nothing was caught")
    }
}
#endif

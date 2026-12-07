#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// Sections on the controller itself (verify/paged-list.md, "Sections"): what the reader sees stays
/// put when a section, a section header, a list header or rows in another section come, go or
/// resize above them; a row that moves to another section moves there; swipe, selection and the
/// empty section's header and footer follow the screen's rules.
@MainActor
@Suite(.serialized) struct PagedListSectionsTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var height: CGFloat = 60
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").frame(maxWidth: .infinity, minHeight: row.height, maxHeight: row.height, alignment: .leading)
        }
    }

    /// The list header's height, read by its view on each draw (Home's tiles growing a row).
    @MainActor final class Chrome {
        var headerHeight: CGFloat = 120
    }

    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let chrome = Chrome()
        var list: PagedListCollectionView { controller.collectionView }

        init(appearance: PagedListAppearance = .plain, listHeader: Bool = false) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            let holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, appearance: appearance, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            if listHeader {
                let chrome = chrome
                controller.listHeader = {
                    AnyView(Color.clear.frame(height: chrome.headerHeight).accessibilityIdentifier("lab.tiles"))
                }
            }
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
        }

        func settle() {
            for _ in 0 ..< 6 {
                list.layoutIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        /// A row's top in the window (nil: not laid out).
        func top(_ id: Int) -> CGFloat? {
            guard let indexPath = indexPath(of: id), let attributes = list.layoutAttributesForItem(at: indexPath) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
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

        /// Scrolls (as a person would, then lets go) so row `id`'s top is at the list's top edge.
        func scroll(toRow id: Int) throws {
            list.tracksInTests = true
            for _ in 0 ..< 3 {
                let path = try #require(indexPath(of: id))
                let minY = try #require(list.layoutAttributesForItem(at: path)?.frame.minY)
                list.contentOffset.y = minY - list.adjustedContentInset.top
                settle()
            }
            list.tracksInTests = false
            settle()
        }

        func sections(_ build: [(String, ClosedRange<Int>, String?, String?)]) -> [PagedListSection<Row>] {
            build.map { PagedListSection($0.0, items: $0.1.map { Row(id: $0) }, header: $0.2, footer: $0.3) }
        }
    }

    // MARK: The reader stays put

    /// A new section with a header appears above the reader (a workspace that starts needing you,
    /// the first pinned row): the rows being read stay where they are. The Workspaces list measured
    /// 9.33 pt when its restore ran before the new section's inset and title were laid out (#72460).
    @Test func aSectionWithAHeaderAppearingAboveKeepsTheReader() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        var shape: [(String, ClosedRange<Int>, String?, String?)] = [("recent", 100 ... 199, "Recent", nil)]
        host.controller.update(sections: host.sections(shape), edge: .end)
        host.settle()
        try host.scroll(toRow: 140)
        let before = try #require(host.top(141))

        shape.insert(("needs", 0 ... 2, "Needs You", "3 waiting"), at: 0)
        host.controller.update(sections: host.sections(shape), edge: .end)
        host.settle()
        let after = try #require(host.top(141))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a section appeared above it")
    }

    /// A row moves from the section the reader reads into a section above them (into Needs You): it
    /// leaves the place it had, the rows the reader reads keep theirs, and it shows in its new section.
    @Test func aRowMovingToASectionAboveKeepsTheReader() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        let needs = PagedListSection("needs", items: [Row(id: 0)], header: "Needs You")
        var recent = (100 ... 199).map { Row(id: $0) }
        host.controller.update(sections: [needs, PagedListSection("recent", items: recent, header: "Recent")], edge: .end)
        host.settle()
        try host.scroll(toRow: 150)
        let before = try #require(host.top(152))

        let moved = recent.remove(at: 120 - 100)
        host.controller.update(sections: [PagedListSection("needs", items: [moved, Row(id: 0)], header: "Needs You"),
                                          PagedListSection("recent", items: recent, header: "Recent")], edge: .end)
        host.settle()
        let after = try #require(host.top(152))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a row above moved to another section")
        let path = try #require(host.indexPath(of: 120))
        #expect(host.list.numberOfItems(inSection: path.section) == 2, "row 120 is in the Needs You section")
    }

    /// A section header above the reader gets longer text (a count that wraps, a larger text size):
    /// it is drawn again and resizes, and the rows the reader reads stay put.
    @Test func aHeaderAboveThatGrowsKeepsTheReader() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        var sections = [PagedListSection("a", items: (0 ... 9).map { Row(id: $0) }, header: "Short"),
                        PagedListSection("b", items: (100 ... 199).map { Row(id: $0) }, header: "Recent")]
        host.controller.update(sections: sections, edge: .end)
        host.settle()
        try host.scroll(toRow: 130)
        let before = try #require(host.top(131))

        sections[0].header = Array(repeating: "A header long enough to wrap onto more lines", count: 4).joined(separator: " ")
        host.controller.update(sections: sections, edge: .end)
        host.settle()
        let after = try #require(host.top(131))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when a header above grew")
    }

    /// The list's own header above every section (Home's pinned tiles) grows by a row of tiles while
    /// the reader is down the list: what they read stays put.
    @Test func aListHeaderThatGrowsKeepsTheReader() throws {
        let host = Host(listHeader: true)
        defer { host.window.isHidden = true }
        let sections = [PagedListSection("rows", items: (0 ... 99).map { Row(id: $0) })]
        host.controller.update(sections: sections, edge: .end)
        host.settle()
        try host.scroll(toRow: 40)
        let before = try #require(host.top(41))

        host.chrome.headerHeight = 240
        host.controller.redrawChrome()
        host.controller.update(sections: sections, edge: .end)
        host.settle()
        let after = try #require(host.top(41))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when the list header grew")
        // Off screen the header keeps the size it had until it is drawn again (UIKit sizes a cell as
        // it comes into view): back at the top of the list it has its new height.
        host.list.tracksInTests = true
        for _ in 0 ..< 3 {
            host.list.contentOffset.y = -host.list.adjustedContentInset.top
            host.settle()
        }
        host.list.tracksInTests = false
        host.settle()
        let header = try #require(host.list.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.height)
        #expect(abs(header - 240) < 0.5, "the list header measured \(header) pt, not its new 240")
    }

    /// Rows inserted at the top of a section above the reader (a page of older rows lands in the
    /// section before, a live row arrives at the top of the list): the reader stays put.
    @Test func rowsInsertedInASectionAboveKeepTheReader() throws {
        let host = Host(appearance: .insetGrouped)
        defer { host.window.isHidden = true }
        var shape: [(String, ClosedRange<Int>, String?, String?)] = [("one", 10 ... 19, "One", "Footer one"),
                                                                      ("two", 100 ... 199, "Two", nil)]
        host.controller.update(sections: host.sections(shape), edge: .end)
        host.settle()
        try host.scroll(toRow: 140)
        let before = try #require(host.top(141))

        shape[0].1 = 0 ... 19
        host.controller.update(sections: host.sections(shape), edge: .end)
        host.settle()
        let after = try #require(host.top(141))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt when rows landed in a section above")
    }

    /// When a window or section replacement leaves only one row from a multi-row anchor, that row
    /// cannot prove it kept its place. It must not pull the reader back to the old window position.
    @Test func aLoneSurvivorDoesNotRestoreTheOldWindowPosition() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        host.controller.update(sections: [PagedListSection("rows", items: (0 ... 199).map { Row(id: $0) })], edge: .end)
        host.settle()
        try host.scroll(toRow: 120)

        host.controller.update(sections: [PagedListSection("rows", items: [Row(id: 120)])], edge: .end)
        host.settle()

        let top = try #require(host.top(120))
        #expect(abs(host.list.contentOffset.y + host.list.adjustedContentInset.top) <= 0.5,
                "the one-row window kept an old content offset of \(host.list.contentOffset.y)")
        #expect(abs(top - host.list.convert(CGPoint(x: 0, y: host.list.adjustedContentInset.top), to: nil).y) <= 0.5,
                "the lone survivor landed at \(top), away from the list's top edge")
    }

    // MARK: The screen's rules

    /// A section with no rows still shows its header and footer (a Settings section whose rows are
    /// all gone), and a list of only such sections is not drawn as empty.
    @Test func anEmptySectionShowsItsHeaderAndFooter() throws {
        let host = Host(appearance: .insetGrouped)
        defer { host.window.isHidden = true }
        host.controller.update(sections: [PagedListSection("secrets", items: [], header: "Secrets", footer: "Add a secret on your Mac.")], edge: .end)
        host.settle()
        #expect(host.list.numberOfSections == 1)
        let header = host.list.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0))
        let footer = host.list.supplementaryView(forElementKind: UICollectionView.elementKindSectionFooter, at: IndexPath(item: 0, section: 0))
        #expect(header != nil, "no header for the empty section")
        #expect(footer != nil, "no footer for the empty section")
        #expect((header as? UICollectionViewListCell)?.contentConfiguration.flatMap { $0 as? UIListContentConfiguration }?.text == "Secrets")
    }

    /// Swipe: a row with no actions has none; a disabled first action is never the full swipe's; a
    /// screen can turn the full swipe off.
    @Test func swipeActionsFollowTheScreensRules() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        host.controller.update(sections: [PagedListSection("a", items: (0 ... 5).map { Row(id: $0) })], edge: .end)
        host.settle()
        var ran: [Int] = []
        host.controller.swipeActions = { row in
            switch row.id {
            case 0: []
            case 1: [PagedListAction("Pause", systemImage: "pause", tint: .orange, isEnabled: false) { ran.append(1) }]
            default: [PagedListAction("Remove", systemImage: "trash", tint: .red, removesRow: true) { ran.append(row.id) }]
            }
        }
        let row0 = try #require(host.indexPath(of: 0))
        let row1 = try #require(host.indexPath(of: 1))
        let row2 = try #require(host.indexPath(of: 2))
        #expect(host.controller.swipeConfiguration(at: row0) == nil, "a row with no actions swipes")
        let disabled = try #require(host.controller.swipeConfiguration(at: row1))
        #expect(!disabled.performsFirstActionWithFullSwipe, "a disabled action is the full swipe's")
        #expect(disabled.actions[0].style == .normal)
        let enabled = try #require(host.controller.swipeConfiguration(at: row2))
        #expect(enabled.performsFirstActionWithFullSwipe)
        #expect(enabled.actions[0].style == .destructive)
        host.controller.allowsFullSwipe = false
        let noFull = try #require(host.controller.swipeConfiguration(at: row2))
        #expect(!noFull.performsFirstActionWithFullSwipe, "the screen turned the full swipe off")
        // A disabled action's handler never runs.
        var finished: Bool?
        disabled.actions[0].handler(disabled.actions[0], UIView()) { finished = $0 }
        #expect(finished == false)
        #expect(ran.isEmpty)
    }

    /// Selection: rows select only with `onSelect`, and only those the screen lets select; a tap on
    /// one reports its row.
    @Test func onlySelectableRowsSelect() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        host.controller.update(sections: [PagedListSection("a", items: (0 ... 5).map { Row(id: $0) })], edge: .end)
        host.settle()
        let row2 = try #require(host.indexPath(of: 2))
        let row3 = try #require(host.indexPath(of: 3))
        #expect(!host.controller.collectionView(host.list, shouldHighlightItemAt: row2), "rows highlight with no onSelect")
        var picked: [Int] = []
        host.controller.onSelect = { picked.append($0.id) }
        host.controller.selectable = { $0.id != 3 }
        #expect(host.list.allowsSelection)
        #expect(host.controller.collectionView(host.list, shouldHighlightItemAt: row2))
        #expect(!host.controller.collectionView(host.list, shouldHighlightItemAt: row3), "a row holding its own control highlights")
        host.controller.collectionView(host.list, didSelectItemAt: row2)
        host.controller.collectionView(host.list, didSelectItemAt: row3)
        #expect(picked == [2])
    }

    /// The away state's callback fires as the indicator's does: once on leaving the newest end,
    /// once on coming back.
    @Test func awayChangesAreReported() throws {
        let host = Host()
        defer { host.window.isHidden = true }
        var changes: [Bool] = []
        host.controller.onAway = { changes.append($0) }
        host.controller.update(sections: [PagedListSection("a", items: (0 ... 99).map { Row(id: $0) })], edge: .end)
        host.settle()
        try host.scroll(toRow: 40)
        try host.scroll(toRow: 50)
        try host.scroll(toRow: 0)
        #expect(changes == [true, false], "away changes: \(changes)")
    }
}
#endif

#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit

/// What the list holds back and keeps (verify/paged-list.md, "Holding updates" and "Heights per
/// text size"): updates while it is off screen, reorders while the person scrolls (and their slide at
/// rest at the top), row and header heights per text size; and the row context menu and edit mode.
@MainActor
@Suite(.serialized) struct PagedListHoldTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        var tall = false
    }

    /// Text that follows the text size (its height does).
    struct RowView: View {
        let row: Row
        var body: some View {
            Text(row.tall ? "Row \(row.id)\nsecond line" : "Row \(row.id)")
                .font(.body)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @MainActor final class Host {
        let window: UIWindow
        let holder: UIView
        let controller: PagedListController<Row, RowView>
        var list: PagedListCollectionView { controller.collectionView }

        init(appearance: PagedListAppearance = .plain, setUp: (PagedListController<Row, RowView>) -> Void = { _ in }) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            let root = UIViewController()
            window.rootViewController = root
            holder = UIView(frame: CGRect(x: 0, y: 200, width: 402, height: 420))
            root.view.addSubview(holder)
            controller = PagedListController(direction: .down, appearance: appearance, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            setUp(controller)
            controller.collectionView.frame = holder.bounds
            holder.addSubview(controller.collectionView)
            window.makeKeyAndVisible()
        }

        isolated deinit {
            // A finished case leaves no visible window behind for the next one.
            window.isHidden = true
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

        func top(_ id: Int) -> CGFloat? {
            guard let path = indexPath(of: id), let attributes = list.layoutAttributesForItem(at: path) else { return nil }
            return list.convert(attributes.frame.origin, to: nil).y
        }

        func height(_ id: Int) -> CGFloat? {
            indexPath(of: id).flatMap { list.layoutAttributesForItem(at: $0)?.frame.height }
        }

        /// The rows of section `id`, in order.
        func rows(inSection id: String) -> [Int] {
            for section in 0 ..< list.numberOfSections {
                guard let key = list.dataSourceSectionKey(section), case .rows(id, _, _) = key else { continue }
                return (0 ..< list.numberOfItems(inSection: section)).compactMap { controller.rowID(at: IndexPath(item: $0, section: section)) }
            }
            return []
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
            controller.scrollViewDidEndDragging(list, willDecelerate: false)
            settle()
        }

        func show(_ a: [Row], _ b: [Row]) {
            controller.update(sections: [PagedListSection("a", items: a, header: "A"), PagedListSection("b", items: b, header: "B")], edge: .end)
        }

        static func rows(_ ids: some Sequence<Int>) -> [Row] { ids.map { Row(id: $0) } }
    }

    // MARK: Off screen

    /// A screen pushed over the list: its updates wait, and only the latest applies, once, as the
    /// list comes back before its first frame.
    @Test func updatesOffScreenWaitUntilTheListComesBack() {
        let host = Host()
        host.controller.update(items: Host.rows(0 ..< 50), edge: .end)
        host.settle()
        host.list.removeFromSuperview()
        #expect(host.list.window == nil)
        let applies = host.controller.applies
        host.controller.update(items: Host.rows(0 ..< 55), edge: .end)
        host.controller.update(items: Host.rows(-3 ..< 60), edge: .end)
        host.controller.update(items: Host.rows(-5 ..< 60), edge: .end)
        #expect(host.controller.applies == applies, "the hidden list was diffed")
        #expect(host.controller.heldAwayUpdates == 3)
        #expect(host.indexPath(of: 59) == nil)
        host.holder.addSubview(host.list)
        #expect(host.controller.applies == applies + 1, "one apply for the three updates, as it came back")
        #expect(host.indexPath(of: 59) != nil)
        #expect(host.indexPath(of: -5) != nil)
    }

    // MARK: Reorders

    /// While the person scrolls, a reorder (a row into another section) waits: the rows keep their
    /// places, their values update in place; it lands in one pass when the list rests, and the row
    /// being read stays put.
    @Test func aReorderWaitsWhileScrollingAndLandsAtRest() throws {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80))
        host.settle()
        try host.scroll(toRow: 40)
        let before = try #require(host.top(40))
        host.list.tracksInTests = true
        var a = Host.rows(0 ..< 20)
        a.remove(at: 5)
        var b = [Row(id: 5)] + Host.rows(20 ..< 80)
        b[b.firstIndex { $0.id == 44 }!].tall = true
        host.show(a, b)
        host.settle()
        #expect(host.controller.heldReorders == 1)
        #expect(host.rows(inSection: "a").contains(5), "the row stayed in its section under the finger")
        let tall = try #require(host.height(44))
        let short = try #require(host.height(43))
        #expect(tall > short + 8, "row 44's new value showed in place (\(tall) pt vs \(short) pt)")
        host.list.tracksInTests = false
        let atRest = try #require(host.top(40))
        host.controller.scrollViewDidEndDragging(host.list, willDecelerate: false)
        host.settle()
        #expect(host.controller.restedReorders == 1)
        #expect(host.rows(inSection: "b").first == 5, "the reorder landed at rest")
        #expect(!host.rows(inSection: "a").contains(5))
        let after = try #require(host.top(40))
        #expect(abs(after - atRest) <= 0.5, "the row being read moved \(after - atRest) pt when the held reorder landed")
        _ = before
    }

    /// A row that arrives below the reader while the person scrolls applies at once (a reorder, and a
    /// row arriving above the reader, wait: PagedListMembershipTests).
    @Test func anArrivalWhileScrollingAppliesAtOnce() throws {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80))
        host.settle()
        try host.scroll(toRow: 40)
        host.list.tracksInTests = true
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80) + [Row(id: 1_000)])
        host.settle()
        host.list.tracksInTests = false
        #expect(host.controller.heldReorders == 0)
        #expect(host.indexPath(of: 1_000) != nil)
    }

    /// At rest at the top, a reorder slides there (the collection view's move) at once.
    @Test func aReorderAtRestAtTheTopSlides() {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80))
        host.settle()
        host.show([Row(id: 30)] + Host.rows(0 ..< 20), Host.rows(20 ..< 80).filter { $0.id != 30 })
        host.settle()
        #expect(host.controller.slidReorders == (UIAccessibility.isReduceMotionEnabled ? 0 : 1))
        #expect(host.rows(inSection: "a").first == 30)
        #expect(abs(host.list.contentOffset.y + host.list.adjustedContentInset.top) <= 0.5, "the list stayed at its top")
    }

    /// Below the top, at rest, a reorder above the reader applies at once and keeps the reader.
    @Test func aReorderBelowTheTopKeepsTheReader() throws {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80))
        host.settle()
        try host.scroll(toRow: 40)
        let before = try #require(host.top(40))
        var a = Host.rows(0 ..< 20)
        a.remove(at: 3)
        host.show(a, [Row(id: 3)] + Host.rows(20 ..< 80))
        host.settle()
        #expect(host.controller.slidReorders == 0)
        #expect(host.controller.heldReorders == 0)
        #expect(host.rows(inSection: "b").first == 3)
        let after = try #require(host.top(40))
        #expect(abs(after - before) <= 0.5, "the row being read moved \(after - before) pt")
    }

    // MARK: Text sizes

    /// A text size shown before measures nothing again: the rows on screen take their heights from
    /// that size's table (WS-18), and headers take their own size's height.
    @Test func aTextSizeShownBeforeMeasuresNothingAgain() throws {
        let host = Host()
        host.show(Host.rows(0 ..< 20), Host.rows(20 ..< 80))
        host.settle()
        let small = try (0 ..< 4).map { try #require(host.height($0)) }
        let header = try #require(host.list.layoutAttributesForSupplementaryElement(
            ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0))?.frame.height)
        host.list.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        host.list.updateTraitsIfNeeded()
        host.settle()
        let large = try (0 ..< 4).map { try #require(host.height($0)) }
        #expect(large[0] > small[0] + 8, "row 0 is \(large[0]) pt at the larger size, \(small[0]) pt before")
        let largeHeader = try #require(host.list.layoutAttributesForSupplementaryElement(
            ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: 0))?.frame.height)
        #expect(largeHeader > header + 4, "the header kept its \(header) pt height at the larger text size (\(largeHeader) pt)")
        host.controller.measuredIDs = []
        host.list.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        host.list.updateTraitsIfNeeded()
        host.settle()
        let back = try (0 ..< 4).map { try #require(host.height($0)) }
        for (was, now) in zip(small, back) {
            #expect(abs(was - now) <= 0.5, "a row is \(now) pt back at the first size, \(was) pt before")
        }
        let measuredAgain = Set(host.controller.measuredIDs ?? []).intersection(0 ..< 4)
        #expect(measuredAgain.isEmpty, "rows measured again at a size shown before: \(measuredAgain.sorted())")
    }

    /// A search or a filter that hides most rows, then cleared, measures none of them again: a hidden
    /// row keeps its height (review of #72461: pruning to the rows shown dropped them all).
    @Test func rowsHiddenByAFilterKeepTheirHeights() throws {
        let host = Host()
        host.list.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        host.list.updateTraitsIfNeeded()
        let all = Host.rows(0 ..< 40)
        host.controller.update(items: all, edge: .end)
        host.settle()
        // Measure the first rows: scroll through them as a person would.
        try host.scroll(toRow: 8)
        try host.scroll(toRow: 0)
        let measured = Set(host.controller.measuredIDs ?? []).union((0 ..< 8).filter { host.height($0) != nil })
        // The filter: two rows left.
        host.controller.update(items: [all[3], all[30]], edge: .end)
        host.settle()
        host.controller.measuredIDs = []
        host.controller.update(items: all, edge: .end)
        host.settle()
        let again = Set(host.controller.measuredIDs ?? []).intersection(measured).intersection(0 ..< 6)
        #expect(again.isEmpty, "rows measured again after the filter was cleared: \(again.sorted())")
    }

    /// The height table is bounded: past its cap, the heights used longest ago go (MEM-CAP).
    @Test func theHeightTableIsBounded() {
        let host = Host()
        let cap = PagedListController<Row, RowView>.heightCap(rows: 10)
        host.controller.update(items: Host.rows(0 ..< 10), edge: .end)
        host.settle()
        // Every value a row ever had stays one entry per row; many rows shown in turn fill it.
        for start in stride(from: 0, to: cap + 400, by: 10) {
            host.controller.update(items: Host.rows(start ..< start + 10), edge: .end)
            host.settle()
        }
        let size = host.list.traitCollection.preferredContentSizeCategory
        #expect(host.controller.rowMeasures > cap, "only \(host.controller.rowMeasures) rows measured: the table never passed its cap")
        #expect(host.controller.heightCount(at: size) <= cap, "\(host.controller.heightCount(at: size)) heights kept, cap \(cap)")
        // Rows no longer held keep their values only up to their own, smaller cap (review M5).
        let absent = PagedListController<Row, RowView>.absentHeightCap(rows: 10)
        #expect(host.controller.heightCount(at: size) <= 10 + absent,
                "\(host.controller.heightCount(at: size)) heights kept for 10 rows held, absent cap \(absent)")
        #expect(host.controller.heightCount(at: size) > 0)
    }

    /// A cell that fits again after the text size changed, before the list's next update, takes its
    /// own (new) size's height, not the old size's (review of #72461, M2).
    @Test func aCellFittingAfterATextSizeChangeUsesItsOwnSize() throws {
        let host = Host()
        host.controller.update(items: Host.rows(0 ..< 20), edge: .end)
        host.settle()
        let small = try #require(host.height(0))
        host.list.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        host.list.updateTraitsIfNeeded()
        // No update from the screen: only the layout that follows the trait.
        host.list.layoutIfNeeded()
        let large = try #require(host.height(0))
        #expect(large > small + 8, "row 0 is \(large) pt after the text size grew, \(small) pt before")
    }

    /// A reorder held under a fling, then a screen pushed over the list before it rests, and no
    /// newer update: the reorder lands as the list comes back, before its first frame (review M3).
    @Test func aReorderHeldWhenTheListLeavesLandsAsItComesBack() {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 3), Host.rows(3 ..< 60))
        host.settle()
        host.list.tracksInTests = true
        host.show(Host.rows([10, 0, 1]), Host.rows([2] + Array(3 ..< 10) + Array(11 ..< 60)))
        #expect(host.controller.heldReorders == 1)
        host.list.removeFromSuperview()
        host.list.tracksInTests = false
        host.settle()
        #expect(host.rows(inSection: "a").first != 10, "the reorder landed while away")
        host.holder.addSubview(host.list)
        #expect(host.rows(inSection: "a").first == 10, "the held reorder did not land on return")
    }

    /// An open context menu holds a reorder like a finger does; it lands when the menu closes (M4).
    @Test func anOpenMenuHoldsAReorder() {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 3), Host.rows(3 ..< 60))
        host.settle()
        host.controller.menuOpened()
        host.show(Host.rows([10, 0, 1]), Host.rows([2] + Array(3 ..< 10) + Array(11 ..< 60)))
        #expect(host.controller.heldReorders == 1)
        #expect(host.rows(inSection: "a").first == 0, "the list reordered under an open menu")
        host.controller.menuClosed()
        host.settle()
        #expect(host.rows(inSection: "a").first == 10)
    }

    /// Edit mode narrows an editable row's content: its height is measured in that mode, not the
    /// full-width one reused (review M2).
    @Test func editModeDoesNotReuseFullWidthHeights() throws {
        let host = Host(appearance: .plain) { $0.canEdit = { _ in true } }
        host.controller.measuredIDs = []
        host.controller.update(items: (0 ..< 10).map { Row(id: $0, tall: true) }, edge: .end)
        host.settle()
        let full = host.controller.rowMeasures
        let measuredFull = Set(host.controller.measuredIDs ?? [])
        host.controller.measuredIDs = []
        host.controller.setEditing(true)
        host.settle()
        #expect(host.list.isEditing)
        #expect(host.controller.rowMeasures > full, "no row measured again in edit mode")
        // Every row shown measured again narrowed: none reused its full-width height.
        let measuredInEdit = Set(host.controller.measuredIDs ?? [])
        let shown = Set(host.list.indexPathsForVisibleItems.compactMap { host.controller.rowID(at: $0) })
        #expect(!shown.isEmpty)
        #expect(shown.isSubset(of: measuredInEdit), "edit mode reused full-width heights: shown \(shown), measured \(measuredInEdit)")
        // Leaving edit mode can measure a row at full width for the first time: the edit-mode pass
        // also sizes the row just past the bottom edge (fleet log of 2026-12-03: its only full-width
        // measure came as edit mode ended). Only such rows measure then. The rows are as tall in both
        // modes here, so leaving edit mode moves nothing and prepares no new row.
        host.controller.measuredIDs = []
        host.controller.setEditing(false)
        host.settle()
        let measuredLeaving = host.controller.measuredIDs ?? []
        #expect(Set(measuredLeaving).isDisjoint(with: measuredFull),
                "rows measured at full width before measured again leaving edit mode: \(measuredLeaving)")
        #expect(Set(measuredLeaving).isSubset(of: measuredInEdit),
                "a row first seen leaving edit mode measured (\(measuredLeaving)); only rows first sized in edit mode may")
        let beforeAgain = host.controller.rowMeasures
        host.controller.measuredIDs = []
        host.controller.setEditing(true)
        host.settle()
        #expect(host.controller.rowMeasures == beforeAgain,
                "edit-mode heights were not kept for the next time: \(host.controller.measuredIDs ?? []) measured again")
    }

    /// A reorder held under a finger, then the list leaves the screen and a newer update arrives:
    /// only the newer update applies on return; the held reorder never lands over it.
    @Test func anUpdateWhileAwaySupersedesAHeldReorder() throws {
        let host = Host { $0.holdsReorders = true }
        host.show(Host.rows(0 ..< 3), Host.rows(3 ..< 60))
        host.settle()
        host.list.tracksInTests = true
        host.show(Host.rows([10, 0, 1]), Host.rows([2] + Array(3 ..< 10) + Array(11 ..< 60)))
        #expect(host.controller.heldReorders == 1)
        host.list.removeFromSuperview()
        // The newer model: row 5 is gone.
        host.show(Host.rows(0 ..< 3), Host.rows(Array(3 ..< 5) + Array(6 ..< 60)))
        host.list.tracksInTests = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.holder.addSubview(host.list)
        host.settle()
        #expect(host.indexPath(of: 5) == nil, "the held reorder brought a removed row back")
        #expect(host.rows(inSection: "a") == [0, 1, 2])
    }

    /// The screen stops letting a row on screen be edited: its delete control goes at once.
    @Test func aRevokedEditPermissionHidesTheDeleteControl() throws {
        var allowed: Set<Int> = [0, 1]
        let host = Host {
            $0.canEdit = { allowed.contains($0.id) }
            $0.swipeActions = { _ in [PagedListAction("Remove", systemImage: "trash", tint: .red, removesRow: true) {}] }
        }
        host.controller.update(items: Host.rows(0 ..< 10), edge: .end)
        host.settle()
        host.controller.setEditing(true)
        host.settle()
        let cell = try #require(host.indexPath(of: 1).flatMap { host.list.cellForItem(at: $0) } as? UICollectionViewListCell)
        #expect(cell.accessories.count == 1)
        allowed = [0]
        host.controller.setEditing(true)
        #expect(cell.accessories.isEmpty, "row 1 still shows its delete control")
    }

    // MARK: Context menu and editing

    @Test func aRowsContextMenuIsTheScreens() throws {
        let host = Host {
            $0.contextMenu = { row in row.id.isMultiple(of: 2) ? UIMenu(children: [UIAction(title: "Pin") { _ in }]) : nil }
        }
        host.controller.update(items: Host.rows(0 ..< 20), edge: .end)
        host.settle()
        let even = try #require(host.indexPath(of: 2))
        let odd = try #require(host.indexPath(of: 3))
        #expect(host.controller.collectionView(host.list, contextMenuConfigurationForItemsAt: [even], point: .zero) != nil)
        #expect(host.controller.collectionView(host.list, contextMenuConfigurationForItemsAt: [odd], point: .zero) == nil)
        #expect(host.controller.collectionView(host.list, contextMenuConfigurationForItemsAt: [even, odd], point: .zero) == nil)
    }

    /// The screen's EditButton: rows the screen lets edit show the delete control (which reveals
    /// their swipe actions); the others show none; a plain list that edits uses list cells.
    @Test func editModeShowsTheDeleteControlOnEditableRows() throws {
        let host = Host {
            $0.canEdit = { $0.id != 1 }
            $0.swipeActions = { _ in [PagedListAction("Remove", systemImage: "trash", tint: .red, removesRow: true) {}] }
        }
        host.controller.update(items: Host.rows(0 ..< 10), edge: .end)
        host.settle()
        host.controller.setEditing(true)
        host.settle()
        #expect(host.list.isEditing)
        let editable = try #require(host.indexPath(of: 0).flatMap { host.list.cellForItem(at: $0) } as? UICollectionViewListCell)
        let fixed = try #require(host.indexPath(of: 1).flatMap { host.list.cellForItem(at: $0) } as? UICollectionViewListCell)
        #expect(editable.accessories.count == 1)
        #expect(fixed.accessories.isEmpty)
        host.controller.setEditing(false)
        #expect(!host.list.isEditing)
        // A list that doesn't edit never enters edit mode.
        let plain = Host()
        plain.controller.update(items: Host.rows(0 ..< 3), edge: .end)
        plain.controller.setEditing(true)
        #expect(!plain.list.isEditing)
    }
}

extension PagedListCollectionView {
    /// The section key at `section` (tests).
    @MainActor func dataSourceSectionKey(_ section: Int) -> PagedListSectionKey? {
        (dataSource as? UICollectionViewDiffableDataSource<PagedListSectionKey, PagedListCellID<Int>>)?.sectionIdentifier(for: section)
    }
}
#endif

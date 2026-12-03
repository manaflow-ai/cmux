import Foundation
import Testing
@testable import CmuxMobileDesign
#if os(iOS)
import SwiftUI
import UIKit
#endif

/// The hooks the screens ported onto PagedList asked for (verify/paged-list.md, "Moving the reader",
/// "A finger began dragging", "Bottom accessory" and "UIKit rows"): a windowed model's reader the
/// screen reads and moves, a drag-began callback, a host that leaves the screen's own bottom inset
/// alone without an accessory, and rows drawn in UIKit at the screen's height.

@MainActor
struct PagedListFocusTests {
    struct Row: Identifiable, Equatable, Sendable, Codable {
        let id: Int
        var text = ""
    }

    static func rows(_ range: ClosedRange<Int>) -> [Row] { range.map { Row(id: $0) } }

    /// Lets every disk read queued so far land (as PagedListModelGuardTests does).
    func drain(_ model: PagedListModel<Row>) async {
        for _ in 0..<4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    func windowed(_ count: Int, window: Int = 120) async -> PagedListModel<Row> {
        let all = Self.rows(0...(count - 1))
        let model = PagedListModel<Row>(direction: .down, memory: .window(window)) { _ in
            PagedListPage(items: all, nextCursor: nil)
        }
        await model.loadFirst()
        await drain(model)
        return model
    }

    /// I7-1: a row far down the list, on disk, comes back with its value and the window centers on it.
    @Test func focusOnASpilledRowBringsItBackCentered() async {
        let model = await windowed(1000)
        #expect(model.items.first?.id == 0)
        #expect(!model.items.contains { $0.id == 700 }, "row 700 should be on disk before the focus")
        let shown = model.items.map(\.id)
        #expect(model.focus(on: 700))
        // Until the new window comes back from disk, the rows shown stay (never an empty list).
        #expect(model.items.map(\.id) == shown, "the list emptied or changed before row 700 landed")
        #expect(model.edge == .loading)
        await drain(model)
        #expect(model.items.first { $0.id == 700 } == Row(id: 700), "row 700's value did not come back from disk")
        let at = model.items.firstIndex { $0.id == 700 }
        #expect(at == 60, "row 700 at \(String(describing: at)) of a window of 120, not its middle")
        #expect(model.readingID == 700)
        #expect(model.valuesInMemory <= 120)
    }

    /// Only a focus keeps the rows shown while its window comes back from disk: the newest-rows jump
    /// shows the rows in memory, never the old far rows (keeping those moved the reader the whole
    /// distance once the head landed: PagedListUITests' huge windowed list).
    @Test func theNewestJumpDoesNotKeepTheOldRows() async {
        let model = await windowed(1000)
        #expect(model.focus(on: 700))
        await drain(model)
        model.reading(700)
        #expect(model.items.contains { $0.id == 700 })
        #expect(!model.items.contains { $0.id == 0 }, "row 0 should be on disk after the focus")
        model.showNewest()
        #expect(!model.items.contains { $0.id == 700 }, "the jump to the newest rows kept the far rows shown")
        await drain(model)
        #expect(model.items.first?.id == 0, "the newest rows did not come back from disk")
        #expect(model.newerEdge == .end)
    }

    /// I7-1: after a focus, the list's reports of other rows (the old rows it still showed, the new
    /// window's first row) don't move the window off the focused row until the list reports it.
    @Test func aFocusedRowHoldsTheWindowUntilTheListReportsIt() async {
        let model = await windowed(1000)
        // No real time in the test: the hold lasts until the list reports the row.
        model.focusHold = 600
        model.reading(10)
        #expect(model.focus(on: 700))
        model.reading(12)
        await drain(model)
        #expect(model.items.contains { $0.id == 700 }, "a report of an old row moved the window back")
        let first = model.items.first?.id ?? -1
        model.reading(first)
        await drain(model)
        #expect(model.items.contains { $0.id == 700 }, "the new window's first row moved it off row 700")
        #expect(model.readingID == 700)
        // The list reports the row: the hold ends, and the reader is the list's again.
        model.reading(700)
        model.reading(first)
        #expect(model.readingID == first)
    }

    /// I7-1: a focused row that leaves the model ends the hold, and the last report it dropped
    /// becomes the reader.
    @Test func aFocusedRowThatLeavesEndsTheHold() async {
        let model = await windowed(1000)
        model.focusHold = 600
        #expect(model.focus(on: 700))
        await drain(model)
        model.reading(660)
        #expect(model.readingID == 700, "a report moved the reader during the hold")
        model.remove(700)
        #expect(model.readingID == 660, "the hold outlived its row")
        model.reading(670)
        #expect(model.readingID == 670)
    }

    /// I7-1: the hold runs out on its own with nothing more reported, and the last report it
    /// dropped becomes the reader (the list never reports a row twice).
    @Test func aFocusHoldRunsOutWithoutAnotherReport() async {
        let model = await windowed(1000)
        model.focusHold = 2
        #expect(model.focus(on: 700))
        // Reported at once, inside the hold (a loaded host's disk reads can outlast a short one).
        model.reading(680)
        #expect(model.readingID == 700, "the report moved the reader during the hold")
        // Nothing more is reported: the hold's own timer ends it.
        let deadline = Date().addingTimeInterval(5)
        while model.readingID != 680, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            await drain(model)
        }
        #expect(model.readingID == 680)
    }

    /// I7-1: a row the model hasn't read is refused, and nothing moves.
    @Test func focusOnAnUnreadRowIsFalse() async {
        let model = await windowed(400)
        let shown = model.items.map(\.id)
        #expect(!model.focus(on: 5000))
        await drain(model)
        #expect(model.items.map(\.id) == shown)
        #expect(model.readingID == nil)
    }

    /// I7-1: an unbounded model holds every row: true for a row it has, nothing to move.
    @Test func focusWithoutAWindowIsTrue() async {
        let all = Self.rows(0...299)
        let model = PagedListModel<Row>(direction: .down) { _ in PagedListPage(items: all, nextCursor: nil) }
        await model.loadFirst()
        #expect(model.focus(on: 250))
        #expect(!model.focus(on: 5000))
        #expect(model.items.count == 300)
        #expect(model.readingID == nil, "an unbounded model keeps no reader")
    }

    /// I7-1: readingID is the row the list last reported, and the newest jump clears it.
    @Test func readingIDFollowsTheReader() async {
        let model = await windowed(400)
        #expect(model.readingID == nil)
        model.reading(50)
        #expect(model.readingID == 50)
        model.reading(80)
        #expect(model.readingID == 80)
        model.showNewest()
        #expect(model.readingID == nil)
    }
}

#if os(iOS) && DEBUG
@MainActor
@Suite(.serialized) struct PagedListPortHooksTests {
    struct Row: Identifiable, Equatable {
        let id: Int
        /// A value-only change: the same row, drawn expanded (taller) or with another label.
        var expanded = false
        var label = 0
    }

    struct RowView: View {
        let row: Row
        var body: some View {
            Text("Row \(row.id)").padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A list in a window (or in a host, with `hosted`).
    @MainActor final class Host {
        let window: UIWindow
        let controller: PagedListController<Row, RowView>
        let host: PagedListHostController?
        var list: PagedListCollectionView { controller.collectionView }

        init(hosted: Bool = false, setUp: (PagedListController<Row, RowView>) -> Void = { _ in }) {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            controller = PagedListController(direction: .down, appearance: .plain, row: { RowView(row: $0) },
                                             edgeView: { _, _ in AnyView(EmptyView()) })
            controller.animatesNewest = false
            setUp(controller)
            if hosted {
                let host = PagedListHostController(list: controller.collectionView, newest: controller.newest)
                window.rootViewController = host
                self.host = host
            } else {
                let root = UIViewController()
                window.rootViewController = root
                controller.collectionView.frame = root.view.bounds
                root.view.addSubview(controller.collectionView)
                host = nil
            }
            window.makeKeyAndVisible()
        }

        isolated deinit {
            // A finished case leaves no visible window behind for the next one.
            window.isHidden = true
        }

        func settle() {
            for _ in 0 ..< 6 {
                host?.view.setNeedsLayout()
                host?.view.layoutIfNeeded()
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

        static func rows(_ ids: some Sequence<Int>) -> [Row] { ids.map { Row(id: $0) } }
    }

    // MARK: I7-2

    /// Every drag the person starts calls the screen's hook, once.
    @Test func aDragCallsTheDragBeganHook() {
        var began = 0
        let host = Host { $0.onDragBegan = { began += 1 } }
        host.controller.update(items: Host.rows(0 ..< 40), edge: .end)
        host.settle()
        #expect(began == 0, "the list's own updates called the drag hook")
        host.controller.scrollViewWillBeginDragging(host.list)
        #expect(began == 1)
        host.controller.scrollViewDidEndDragging(host.list, willDecelerate: false)
        host.controller.scrollViewWillBeginDragging(host.list)
        #expect(began == 2)
    }

    /// The modifier reaches the list's controller.
    @Test func theDragBeganModifierReachesTheController() {
        var began = 0
        let view = PagedList(direction: .down, items: Host.rows(0 ..< 3), phase: .loaded, edge: .end,
                             loadMore: {}, retry: {}, row: { RowView(row: $0) }, empty: { EmptyView() })
            .pagedOnDragBegan { began += 1 }
        #expect(view.onDragBegan != nil)
        let controller = PagedListController<Row, RowView>(direction: .down, appearance: .plain, row: { RowView(row: $0) },
                                                           edgeView: { _, _ in AnyView(EmptyView()) })
        controller.onDragBegan = view.onDragBegan
        controller.scrollViewWillBeginDragging(controller.collectionView)
        #expect(began == 1)
    }

    /// The three modifiers reach the list through a real SwiftUI host (PagedListConfig.apply and
    /// the representable's update): the drag hook, UIKit rows, the bottom room.
    @Test func theModifiersReachTheListThroughSwiftUI() throws {
        final class Count { var began = 0 }
        let count = Count()
        let view = PagedList(direction: .down, items: Host.rows(0 ..< 30), phase: .loaded, edge: .end,
                             loadMore: {}, retry: {}, row: { RowView(row: $0) }, empty: { EmptyView() })
            .pagedIdentifier("portHooks.list")
            .pagedOnDragBegan { count.began += 1 }
            .pagedUIKitRows({ row in
                var content = UIListContentConfiguration.cell()
                content.text = "UIKit \(row.id)"
                return content
            }, height: { _, _ in 64 })
            .pagedBottomInset(88)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0 ..< 10 {
            window.layoutIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        func find(_ view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView, list.accessibilityIdentifier == "portHooks.list" { return list }
            for sub in view.subviews { if let hit = find(sub) { return hit } }
            return nil
        }
        let list = try #require(find(window), "no list in the hosted PagedList")
        #expect(list.contentInset.bottom == 88, "the room is not the list's bottom inset: \(list.contentInset.bottom)")
        let cell = try #require(list.visibleCells.first { $0.contentConfiguration is UIListContentConfiguration },
                                "no row drawn with the screen's UIKit content")
        #expect(abs(cell.frame.height - 64) < 0.5)
        list.delegate?.scrollViewWillBeginDragging?(list)
        #expect(count.began == 1)
    }

    // MARK: I8-1

    /// A host with only an indicator keeps the screen's own bottom inset (the Feed's keyboard inset);
    /// with an accessory the host's inset wins; removing the accessory gives the inset back (0) once,
    /// and then the screen's inset stays again.
    @Test func theHostOwnsTheBottomInsetOnlyWithAnAccessory() throws {
        let host = Host(hosted: true)
        let pagedHost = try #require(host.host)
        pagedHost.loadViewIfNeeded()
        pagedHost.setIndicator({ newest in AnyView(PagedListNewestPill(newest, direction: .down)) }, direction: .down)
        host.controller.update(items: Host.rows(0 ..< 60), edge: .end)
        host.settle()

        host.list.contentInset.bottom = 300
        host.settle()
        #expect(host.list.contentInset.bottom == 300, "a host with no accessory reset the screen's bottom inset")
        #expect(!pagedHost.ownsBottomInset)

        pagedHost.setAccessory(AnyView(Color.red.frame(height: 60)), followsKeyboard: true)
        for _ in 0 ..< 10 where pagedHost.accessoryHeight < 1 { host.settle() }
        host.settle()
        #expect(pagedHost.ownsBottomInset)
        #expect(pagedHost.accessoryHeight > 50, "the accessory never measured (\(pagedHost.accessoryHeight))")
        #expect(abs(host.list.contentInset.bottom - pagedHost.accessoryHeight) < 1,
                "inset \(host.list.contentInset.bottom), accessory \(pagedHost.accessoryHeight): the host's inset did not win")

        pagedHost.setAccessory(nil, followsKeyboard: true)
        host.settle()
        #expect(host.list.contentInset.bottom == 0, "the host kept the inset it set after its accessory went")
        #expect(!pagedHost.ownsBottomInset)

        host.list.contentInset.bottom = 120
        host.settle()
        #expect(host.list.contentInset.bottom == 120, "the host reset the screen's inset again")
    }

    // MARK: I7-4 (2), pagedBottomInset

    /// A plain list's room: its bottom inset, out of the visible area (visibleBottom, `.visible`);
    /// back to 0 once when it goes, and then the screen's own inset stays.
    @Test func aPlainListsBottomRoomIsOutOfTheVisibleArea() throws {
        let host = Host()
        let control = PagedListControl<Int>()
        host.controller.attach(control)
        host.controller.update(items: Host.rows(0 ..< 80), edge: .end)
        host.settle()
        let before = control.visibleBottom
        host.controller.bottomRoom = 88
        host.controller.applyBottomRoom()
        host.settle()
        #expect(host.list.contentInset.bottom == 88)
        #expect(abs(before - control.visibleBottom - 88) < 0.5, "visibleBottom \(control.visibleBottom), was \(before)")
        // A row below the visible area, scrolled to `.visible`, ends above the room.
        var result: PagedListScrollResult?
        control.scrollTo(30, at: .visible, animated: false) { result = $0 }
        for _ in 0 ..< 10 where result == nil { host.settle() }
        #expect(result == .arrived)
        let frame = try #require(control.frame(of: 30))
        #expect(abs(frame.maxY - control.visibleBottom) < 1, "row 30 ends at \(frame.maxY), the visible area at \(control.visibleBottom)")
        // The room goes: the inset is given back once, then the screen's own stays.
        host.controller.bottomRoom = 0
        host.controller.applyBottomRoom()
        #expect(host.list.contentInset.bottom == 0)
        host.list.contentInset.bottom = 40
        host.controller.applyBottomRoom()
        #expect(host.list.contentInset.bottom == 40, "the list reset the screen's own inset")
    }

    /// In a host the room adds to the accessory's inset, and alone (an indicator only) it is the inset.
    @Test func aHostsBottomRoomAddsToTheAccessory() throws {
        let host = Host(hosted: true)
        let pagedHost = try #require(host.host)
        pagedHost.loadViewIfNeeded()
        pagedHost.setIndicator({ newest in AnyView(PagedListNewestPill(newest, direction: .down)) }, direction: .down)
        host.controller.update(items: Host.rows(0 ..< 60), edge: .end)
        host.settle()
        pagedHost.setBottomRoom(88)
        host.settle()
        #expect(host.list.contentInset.bottom == 88, "an indicator-only host with room: \(host.list.contentInset.bottom)")
        pagedHost.setAccessory(AnyView(Color.red.frame(height: 60)), followsKeyboard: true)
        for _ in 0 ..< 10 where pagedHost.accessoryHeight < 1 { host.settle() }
        host.settle()
        #expect(pagedHost.accessoryHeight > 50)
        #expect(abs(host.list.contentInset.bottom - pagedHost.accessoryHeight - 88) < 1,
                "inset \(host.list.contentInset.bottom), accessory \(pagedHost.accessoryHeight) + room 88")
        pagedHost.setAccessory(nil, followsKeyboard: true)
        pagedHost.setBottomRoom(0)
        host.settle()
        #expect(host.list.contentInset.bottom == 0)
        #expect(!pagedHost.ownsBottomInset)
    }

    // MARK: I8-2

    /// A plain list with UIKit rows draws each row with the screen's content view at the screen's
    /// height: no hosting configuration, no Auto Layout measure.
    @Test func uikitRowsDrawTheScreensContentAtItsHeight() throws {
        var asked: [CGFloat] = []
        let host = Host { controller in
            controller.uikitContent = { row in
                var content = UIListContentConfiguration.cell()
                content.text = "UIKit \(row.id)"
                return content
            }
            controller.uikitHeight = { row, width in
                asked.append(width)
                return row.id.isMultiple(of: 2) ? 77 : 55
            }
        }
        host.controller.update(items: Host.rows(0 ..< 20), edge: .end)
        host.settle()
        #expect(host.controller.rowMeasures == 0, "a UIKit row with a known height was measured by Auto Layout")
        #expect(!asked.isEmpty)
        #expect(asked.allSatisfy { abs($0 - 402) < 1 }, "heights asked at widths \(Set(asked))")
        for id in [0, 1, 2, 3] {
            let path = try #require(host.indexPath(of: id))
            let cell = try #require(host.list.cellForItem(at: path))
            let content = cell.contentConfiguration as? UIListContentConfiguration
            #expect(content?.text == "UIKit \(id)", "row \(id) is not the screen's UIKit content")
            let height = host.list.layoutAttributesForItem(at: path)?.frame.height
            #expect(height == (id.isMultiple(of: 2) ? 77 : 55), "row \(id) is \(String(describing: height)) tall")
            // The cell gives the layout the screen's height without an Auto Layout pass.
            let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
            attributes.size = CGSize(width: 402, height: 10)
            let fitted = cell.preferredLayoutAttributesFitting(attributes)
            #expect(fitted.size.height == (id.isMultiple(of: 2) ? 77 : 55))
        }
        #expect(host.controller.rowMeasures == 0)
    }

    /// A UIKit row whose height the screen leaves to Auto Layout (nil) is measured.
    @Test func aUIKitRowWithNoHeightIsMeasured() {
        let host = Host { controller in
            controller.uikitContent = { row in
                var content = UIListContentConfiguration.cell()
                content.text = "UIKit \(row.id)"
                return content
            }
            controller.uikitHeight = { _, _ in nil }
        }
        host.controller.update(items: Host.rows(0 ..< 5), edge: .end)
        host.settle()
        #expect(host.controller.rowMeasures > 0)
        #expect(host.indexPath(of: 0).flatMap { host.list.layoutAttributesForItem(at: $0)?.frame.height }.map { $0 > 20 } == true)
    }

    // MARK: I8-6

    /// A UIKit row takes a new value of the same row (Show more, Read/Unread): it draws the new content
    /// at the new value's height, and a change that keeps the height draws the new content too.
    @Test(.timeLimit(.minutes(1))) func aUIKitRowRedrawsAndResizesOnAValueOnlyChange() throws {
        let host = Host { controller in
            controller.uikitContent = { row in
                var content = UIListContentConfiguration.cell()
                content.text = "UIKit \(row.id) \(row.expanded ? "expanded" : "short") \(row.label)"
                return content
            }
            controller.uikitHeight = { row, _ in row.expanded ? 175 : 55 }
        }
        var rows = Host.rows(0 ..< 20)
        host.controller.update(items: rows, edge: .end)
        host.settle()
        func text(_ id: Int) -> String? {
            host.indexPath(of: id).flatMap { host.list.cellForItem(at: $0) }
                .flatMap { ($0.contentConfiguration as? UIListContentConfiguration)?.text }
        }
        func height(_ id: Int) -> CGFloat? {
            host.indexPath(of: id).flatMap { host.list.layoutAttributesForItem(at: $0)?.frame.height }
        }
        #expect(text(2) == "UIKit 2 short 0")
        #expect(height(2) == 55)

        rows[2].expanded = true
        host.controller.update(items: rows, edge: .end)
        host.settle()
        #expect(text(2) == "UIKit 2 expanded 0", "the expanded row still draws \(String(describing: text(2)))")
        let grown = height(2)
        #expect(grown == 175, "the expanded row is \(String(describing: grown)) pt, not 120 pt taller")
        let cell = try #require(host.indexPath(of: 2).flatMap { host.list.cellForItem(at: $0) })
        #expect(abs(cell.frame.height - 175) < 0.5, "the cell is \(cell.frame.height) pt")

        rows[3].label = 1
        host.controller.update(items: rows, edge: .end)
        host.settle()
        #expect(text(3) == "UIKit 3 short 1", "the relabeled row still draws \(String(describing: text(3)))")
        #expect(height(3) == 55)
    }
}
#endif
